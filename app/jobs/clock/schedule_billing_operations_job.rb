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
      due_cards = ContractRateCard.due_for_billing(timestamp).distinct
        .order("contracts.customer_id").pluck("contracts.customer_id")
      units_customers = BillingOperation.pending.units_changes.where(billing_at: ..timestamp)
        .joins(:customer, :contract_rate_card)
        .where(customers: {deleted_at: nil}, contract_rate_cards: {deleted_at: nil})
        .distinct.pluck(:customer_id)
      (due_cards | Customer.with_due_periodic_operations(timestamp).order(:id).ids | units_customers).sort
    end
  end
end
