# frozen_string_literal: true

module Clock
  # Saved work can still be due after its card loses its last live rate.
  class ScheduleBillingOperationsJob < ClockJob
    unique :until_executed, on_conflict: :log, lock_ttl: 30.minutes

    def perform
      due_customer_ids.each { |customer_id| BillingOperations::ScheduleJob.perform_later(customer_id) }
    end

    private

    def due_customer_ids
      timestamp = Time.current
      # Saved operations of an organization pending deletion are still processed: they hold its final invoices.
      pending_deletion = {organization_id: Organization.pending_deletion.select(:id)}
      due_cards = ContractRateCard.due_for_billing(timestamp).where.not(customers: pending_deletion).distinct
        .order("contracts.customer_id").pluck("contracts.customer_id")
      due_cards | Customer.with_due_periodic_operations(timestamp).where.not(pending_deletion).order(:id).ids
    end
  end
end
