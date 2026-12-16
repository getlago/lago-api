# frozen_string_literal: true

module BillingOperations
  # Called under the billing-schedule lock when a standalone fee is marked paid.
  class ScheduleLatePaymentService < BaseService
    Result = BaseResult

    def initialize(fee:)
      @fee = fee
      super
    end

    def call
      window = fee_window
      return result unless window

      timestamp = Time.current
      contract_rate_card = eligible_contract_rate_card(timestamp, window.begin)
      return result unless contract_rate_card&.regroups_paid_fees?

      schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
      obligation = schedule.obligation_at(window.begin)
      return result unless obligation

      customer_id = contract_rate_card.contract.customer_id
      operations = regroup_operations.where(customer_id:)
      return result unless closed_obligation?(operations, obligation)

      unless operations.pending.late_payment.exists?(coverage_started_at: window.begin, coverage_ended_at: window.end)
        # Recover the fee's original dates even if a rate change or termination shortened the live segment.
        # For example, a fee priced for Jan 1–14 still covers those dates if a new rate starts Jan 10.
        segment = obligation.segment_at(window.begin)
        create_operation(contract_rate_card, obligation, segment.with(started_at: window.begin, ended_at: window.end), timestamp)
      end
      ProcessJob.perform_after_commit(customer_id)
      result
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :fee

    def regroup_operations
      BillingOperation.where(organization_id: fee.organization_id, contract_rate_card_id: fee.contract_rate_card_id,
        action_type: "regroup_paid_fees")
    end

    def eligible_contract_rate_card(timestamp, started_at)
      return unless fee.invoiceable_type == Product.polymorphic_name

      # Skip schedule construction unless a completed regroup covers the start of the fee.
      closed = regroup_operations.periodic.completed.where(cancelled_at: nil, coverage_started_at: ..started_at)
        .where("coverage_ended_at > ?", started_at)
      organization_id = fee.organization_id
      ContractRateCard.priced.includes(:rate_card, contract: :customer)
        .merge(Contract.eligible_for_billing(timestamp))
        .where(
          contracts: {organization_id:},
          customers: {organization_id:, deleted_at: nil},
          rate_cards: {organization_id:, product_id: fee.invoiceable_id}
        )
        .find_by(organization_id:, contract_id: fee.contract_id, id: closed.select(:contract_rate_card_id))
    end

    def fee_window
      from, to = fee.properties.values_at("charges_from_datetime", "charges_to_datetime")
      return unless from.is_a?(String) && to.is_a?(String)

      started_at = Time.iso8601(from)
      ended_at = BillingSegment.exclusive_end(Time.iso8601(to))
      (started_at...ended_at) if started_at < ended_at
    rescue ArgumentError
      nil
    end

    def closed_obligation?(operations, obligation)
      matching = operations.periodic.where(
        cancelled_at: nil, target_cycle_started_at: obligation.cycle.started_at,
        coverage_started_at: obligation.coverage_started_at, coverage_ended_at: obligation.coverage_ended_at
      )
      !matching.pending.exists? && matching.completed.exists?
    end

    def create_operation(contract_rate_card, obligation, segment, timestamp)
      recovery = obligation.with(segments: [segment])
      CreateService.call!(contract_rate_card:, action_type: "regroup_paid_fees", reason: :late_payment,
        planned_operation: Schedule::PlannedOperation.new(obligation: recovery, billing_at: timestamp))
    end
  end
end
