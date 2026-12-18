# frozen_string_literal: true

module Customers
  class ViesCheckJob < ApplicationJob
    RETRY_DELAYS = [5.minutes, 5.minutes, 10.minutes, 20.minutes, 40.minutes].freeze
    MAX_RETRY_DELAY = 1.hour
    # A check enqueued for a new number while this one runs is dropped by the runtime lock,
    # so the current number is checked again once this job has released it.
    RECHECK_DELAY = 30.seconds

    queue_as :default

    # until_and_while_executing takes the enqueue lock (keyed on the customer) so
    # duplicate enqueues while one is pending are deduped, then releases it before
    # perform runs and holds a separate runtime lock during execution. Releasing the
    # enqueue lock before perform is what lets schedule_retry re-enqueue this job for
    # the same customer from inside perform without being dropped.
    # The retry is scheduled with a delay (RETRY_DELAYS starts at 5 minutes), so by
    # the time it runs the current job has finished and released the runtime lock,
    # and the retry is not dropped by the runtime guard either.
    unique :until_and_while_executing, on_conflict: :log

    def perform(customer)
      checked_number = customer.tax_identification_number
      vies_check_result = Customers::ViesCheckService.call(customer:)

      if vies_check_result.success?
        # with_lock reloads the customer: a number saved during the check makes this result stale.
        applied = customer.with_lock do
          next false if customer.tax_identification_number != checked_number

          Customers::ApplyTaxesService.call(
            customer: customer,
            tax_codes: [vies_check_result.tax_code]
          )
          true
        end
        return ViesCheckJob.set(wait: RECHECK_DELAY).perform_later(customer) unless applied

        # Finalize any invoices that were blocked by VIES
        enqueue_pending_invoice_finalization(customer)
      else
        schedule_retry(customer, vies_check_result)
      end
    end

    private

    def schedule_retry(customer, vies_check_result)
      return unless vies_check_result.pending_vies_check

      ViesCheckJob.set(wait: retry_delay(vies_check_result.pending_vies_check)).perform_later(customer)
    end

    def enqueue_pending_invoice_finalization(customer)
      # status :open + tax_status :pending only occurs for gated invoices and
      # credit purchases waiting for taxes: EnsureCompletedViesCheckService and
      # CreateCreditPurchaseService keep VIES-blocked invoices :open instead of
      # :pending, so adding :open to the status set is enough to pick them up.
      customer.invoices
        .where(status: %i[pending open], tax_status: :pending)
        .find_each do |invoice|
          Invoices::FinalizePendingViesInvoiceJob.perform_later(invoice)
        end
    end

    def retry_delay(pending_vies_check)
      RETRY_DELAYS[pending_vies_check.attempts_count.to_i - 1] || MAX_RETRY_DELAY
    end
  end
end
