# frozen_string_literal: true

module Customers
  class ViesCheckJob < ApplicationJob
    RETRY_DELAYS = [5.minutes, 5.minutes, 10.minutes, 20.minutes, 40.minutes].freeze
    MAX_RETRY_DELAY = 1.hour

    queue_as :default

    # until_and_while_executing takes the enqueue lock (keyed on the customer and the VAT number
    # being checked) so duplicate enqueues while one is pending are deduped, then releases it
    # before perform runs and holds a separate runtime lock during execution. Releasing the
    # enqueue lock before perform is what lets schedule_retry re-enqueue this job for the same
    # customer from inside perform without being dropped. Including the VAT number in the key
    # lets a check for a new VAT number be enqueued while a previous one is still running.
    # The retry is scheduled with a delay (RETRY_DELAYS starts at 5 minutes), so by
    # the time it runs the current job has finished and released the runtime lock,
    # and the retry is not dropped by the runtime guard either.
    unique :until_and_while_executing, on_conflict: :log

    def perform(customer, tax_identification_number = nil)
      checked_tax_identification_number = tax_identification_number.nil? ? customer.tax_identification_number : tax_identification_number
      vies_check_result = Customers::ViesCheckService.call(
        customer:,
        tax_identification_number: checked_tax_identification_number
      )

      if vies_check_result.stale
        ensure_current_vies_check(customer)
      elsif vies_check_result.success?
        apply_taxes_if_current(customer, checked_tax_identification_number, vies_check_result)
      else
        schedule_retry(customer, checked_tax_identification_number, vies_check_result)
      end
    end

    private

    def apply_taxes_if_current(customer, tax_identification_number, vies_check_result)
      applied = false
      customer.with_lock do
        if current_vies_check?(customer, tax_identification_number)
          Customers::ApplyTaxesService.call(
            customer: customer,
            tax_codes: [vies_check_result.tax_code]
          )
          applied = true
        end
      end

      if applied
        # Finalize any invoices that were blocked by VIES
        enqueue_pending_invoice_finalization(customer)
      else
        ensure_current_vies_check(customer)
      end
    end

    def current_vies_check?(customer, tax_identification_number)
      return false unless customer.tax_identification_number == tax_identification_number

      pending_vies_check = customer.pending_vies_check
      pending_vies_check.nil? || pending_vies_check.tax_identification_number == tax_identification_number
    end

    def ensure_current_vies_check(customer)
      current_customer = Customer.find_by(id: customer.id)
      return if current_customer&.tax_identification_number.blank?
      return unless current_customer.billing_entity.eu_tax_management?

      pending_vies_check = PendingViesCheck.find_by(customer_id: current_customer.id)
      return unless pending_vies_check&.tax_identification_number == current_customer.tax_identification_number

      ViesCheckJob.perform_later(current_customer, current_customer.tax_identification_number)
    end

    def schedule_retry(customer, tax_identification_number, vies_check_result)
      return unless vies_check_result.pending_vies_check

      ViesCheckJob.set(wait: retry_delay(vies_check_result.pending_vies_check))
        .perform_later(customer, tax_identification_number)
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
