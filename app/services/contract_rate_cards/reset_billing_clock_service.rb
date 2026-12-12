# frozen_string_literal: true

module ContractRateCards
  # Saved due work keeps its wake date; only completed coverage anchors a new plan.
  # With keep_after_partial_cycle, a card whose last completed periodic coverage
  # ended inside a cycle keeps its cursor.
  class ResetBillingClockService < BaseService
    Result = BaseResult[:contract_rate_card, :schedule, :planned_operation]

    def initialize(contract_rate_card:, timestamp: Time.current, keep_after_partial_cycle: false)
      @contract_rate_card = contract_rate_card
      @timestamp = timestamp
      @keep_after_partial_cycle = keep_after_partial_cycle
      super
    end

    def call
      if contract_rate_card.periodic_billing_action && contract_rate_card.rate_card.rates.to_a.any?
        result.schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
      end
      result.contract_rate_card = contract_rate_card
      return result if keep_after_partial_cycle && partial_cycle_billed?

      pending = contract_rate_card.earliest_pending_periodic_operation
      next_billing_at = if pending && pending.billing_at <= timestamp
        pending.billing_at
      elsif result.schedule
        result.planned_operation = BillingOperations::Schedule::BuildPlannedOperation.call!(
          schedule: result.schedule, **planning
        ).planned_operation
        result.planned_operation&.billing_at
      end
      contract_rate_card.update!(next_billing_at:) unless contract_rate_card.next_billing_at == next_billing_at
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :contract_rate_card, :timestamp, :keep_after_partial_cycle

    def planning
      previous_operation = contract_rate_card.latest_completed_periodic_operation
      previous_operation ? {previous_operation:} : {at: contract_rate_card.effective_date_in_customer_timezone}
    end

    # next_obligation skips the cycle holding the stub's end, so a reset would
    # leave the stub's remainder unbilled.
    def partial_cycle_billed?
      coverage_ended_at = contract_rate_card.latest_completed_periodic_operation&.coverage_ended_at
      return false unless result.schedule && coverage_ended_at

      obligation = result.schedule.obligation_at(coverage_ended_at)
      obligation.present? && obligation.coverage_started_at < coverage_ended_at
    end
  end
end
