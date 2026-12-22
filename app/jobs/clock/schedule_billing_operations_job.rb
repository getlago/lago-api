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
      due_cards = ContractRateCard.due_for_billing(timestamp)
        .where.not(contracts: {customer_id: closing_customer_ids})
        .where.not(contracts: {customer_id: paused_customer_ids})
        .distinct.order("contracts.customer_id").pluck("contracts.customer_id")
      due_terms = ContractRateCardTerm.due_for_reconciliation(timestamp).where.not(contracts: {customer_id: closing_customer_ids})
        .where.not(contracts: {customer_id: paused_customer_ids})
        .distinct.pluck("contracts.customer_id")
      due_operations = Customer.with_due_billing_operations(timestamp).where.not(id: closing_customer_ids)
        .where.not(id: paused_customer_ids).order(:id).ids
      (due_terms | due_cards | due_operations).sort
    end

    # A contract of an organization pending deletion waits for its termination, which keeps its overdue coverage on the
    # cursor: billed now, a new advance cycle would be invoiced to a closed organization.
    def closing_customer_ids
      Contract.active.where(organization_id: Organization.pending_deletion.select(:id)).select(:customer_id)
    end

    # A deactivated organization bills no contract until it is reactivated.
    def paused_customer_ids
      Customer.where(organization_id: Organization.billing_paused.select(:id)).select(:id)
    end
  end
end
