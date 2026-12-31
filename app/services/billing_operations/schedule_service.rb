# frozen_string_literal: true

module BillingOperations
  class ScheduleService < BaseService
    Result = BaseResult[:billing_operations]

    def initialize(customer:, timestamp: Time.current, reconcile_units: true)
      @reconcile_units = reconcile_units
      @customer = customer
      @timestamp = timestamp
      super
    end

    def call
      result.billing_operations = []
      return result.not_found_failure!(resource: "customer") unless customer

      scheduled_operations = []
      Customers::LockService.call!(customer:, scope: :billing_schedule) do
        ApplicationRecord.transaction(requires_new: true) do
          contracts = schedulable_contracts
          scheduled_operations.concat(reconcile_due_terms(contracts)) if reconcile_units
          ContractRateCard.due_for_billing(timestamp)
            .where(organization_id: customer.organization_id).merge(contracts)
            .preload(rate_card: [:rates, {product: :billable_metric}], rate_phases: :rate_override, contract: :customer)
            .preload(:organization, :latest_completed_periodic_operation, :earliest_pending_periodic_operation)
            .find_in_batches do |cards|
              previous_operations_by_card = BillingOperation.latest_periodic_by_card(cards, organization_id: customer.organization_id, through: timestamp)
              from = cards.map { |card| previous_operations_by_card[card.id]&.coverage_ended_at || card.effective_date_in_billing_timezone }.min
              histories = ContractRateCardUnitsHistoryQuery.call!(organization: customer.organization,
                contract_rate_cards: cards, from:, billing_only: true).histories
              cards.each { |card| scheduled_operations.concat(schedule_card(card, previous_operations_by_card[card.id], histories[card.id])) }
            end
        end
      end
      result.billing_operations = scheduled_operations
      result
    rescue ActiveRecord::RecordInvalid => error
      result.record_validation_failure!(record: error.record)
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :customer, :timestamp, :reconcile_units

    def schedulable_contracts
      # A queued job can outlive the deletion request. Share the row lock with other
      # schedulers while keeping deletion from starting between this check and the writes.
      organization = Organization.select(:id, :deletion_requested_at).lock("FOR SHARE").find(customer.organization_id)
      contracts = customer.contracts.where(organization_id: customer.organization_id)
      organization.pending_deletion? ? contracts.terminated : contracts
    end

    def reconcile_due_terms(contracts)
      terms = ContractRateCardTerm.due_for_reconciliation(timestamp)
        .where(organization_id: customer.organization_id).merge(contracts)
        .preload(contract_rate_card: [:organization, {rate_card: [:rates, :product], rate_phases: :rate_override, contract: :customer}])
      terms.filter_map { |term| reconcile_term(term) }
    end

    # Leave failed terms due for the next clock run without rolling back other cards.
    def reconcile_term(term)
      ApplicationRecord.transaction(requires_new: true) do
        card = term.contract_rate_card
        schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule if card.rate_card.rates.any?
        ReconcileScheduledUnitsService.call!(term:, schedule:, timestamp:).operation
      end
    rescue BaseService::FailedResult, ActiveRecord::RecordInvalid => error
      Rails.logger.error("Failed to reconcile scheduled units term_id=#{term.id} organization_id=#{term.organization_id} error=#{error.message}")
      nil
    end

    def schedule_card(contract_rate_card, previous_operation, units_history)
      schedule = ContractRateCards::ResetBillingClockService.call!(contract_rate_card:, timestamp:).schedule
      return [] unless schedule

      Schedule::DueOperationsService.call!(contract_rate_card:, schedule:, timestamp:, previous_operation:, units_history:).billing_operations
    end
  end
end
