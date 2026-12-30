# frozen_string_literal: true

module Clock
  # Billing can commit before finalization fails, leaving no due work to trigger another run.
  class RetryGeneratingContractInvoicesJob < ClockJob
    unique :until_executed, on_conflict: :log, lock_ttl: 1.hour

    BATCH_SIZE = 500

    def perform
      dispatched = Set.new

      stale_invoices.in_batches(of: BATCH_SIZE, cursor: [:created_at, :id], use_ranges: true) do |batch|
        eligible_customer_ids(batch).each do |customer_id|
          next unless dispatched.add?(customer_id)

          BillingOperations::ProcessJob.perform_later(customer_id, recovery_only: true)
        end
      end
    end

    private

    def stale_invoices
      Invoice.generating.where(invoice_type: %i[advance_charges contract], created_at: ..1.hour.ago)
    end

    def eligible_customer_ids(batch)
      invoices = batch.without_paused_billing
        .joins(:customer).merge(Customer.kept)
        .order(:customer_id, :id)
        .pluck(:id, :customer_id, :organization_id, customers: :organization_id)

      completed = BillingOperation.completed.where(invoice_id: invoices.map(&:first))
        .distinct.pluck(:invoice_id, :organization_id).to_set

      invoices.filter_map do |invoice_id, customer_id, organization_id, customer_organization_id|
        next unless organization_id == customer_organization_id

        customer_id if completed.include?([invoice_id, organization_id])
      end
    end
  end
end
