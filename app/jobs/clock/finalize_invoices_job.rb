# frozen_string_literal: true

module Clock
  class FinalizeInvoicesJob < ClockJob
    unique :until_executed, on_conflict: :log

    def perform
      # The drafts of a deactivated organization wait for its reactivation.
      Invoice.ready_to_be_finalized.without_paused_billing.find_each do |invoice|
        Invoices::FinalizeJob.perform_later(invoice)
      end
    end
  end
end
