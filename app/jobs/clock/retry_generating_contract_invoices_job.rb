# frozen_string_literal: true

module Clock
  # Billing can commit before finalization fails, leaving no due work to trigger another run.
  class RetryGeneratingContractInvoicesJob < ClockJob
    unique :until_executed, on_conflict: :log, lock_ttl: 1.hour

    BATCH_SIZE = 500

    def perform
      dispatched = Set.new

      stale_invoices.in_batches(of: BATCH_SIZE, cursor: [:created_at, :id], use_ranges: true) do |batch|
        eligible_customer_ids(batch.ids).each do |customer_id|
          next unless dispatched.add?(customer_id)

          BillingOperations::ProcessJob.perform_later(customer_id, recovery_only: true)
        end
      end
    end

    private

    def stale_invoices
      # Page through invoices first so the join only looks up operations for this batch.
      Invoice.generating_for_contract_billing.where(created_at: ..1.hour.ago)
    end

    def eligible_customer_ids(invoice_ids)
      Invoice.ready_for_contract_finalization.where(id: invoice_ids).without_paused_billing
        .joins(:customer).merge(Customer.kept)
        .order(:customer_id)
        .pluck(:customer_id, :organization_id, customers: :organization_id)
        .filter_map { |customer_id, invoice_org_id, customer_org_id| customer_id if invoice_org_id == customer_org_id }
    end
  end
end
