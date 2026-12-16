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

      obligation = late_payment_obligation(window.begin)
      return result unless obligation

      create_operation(eligible_contract_rate_card, obligation, window)
      ProcessJob.perform_after_commit(fee.contract.customer_id)
      result
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :fee

    def late_payment_obligation(started_at)
      saved_cutoff = saved_regroup_cutoff(started_at)
      return if saved_cutoff && fee.succeeded_at <= saved_cutoff

      contract_rate_card = eligible_contract_rate_card
      return unless contract_rate_card&.regroups_paid_fees?

      schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule
      obligation = schedule.obligation_at(started_at)
      obligation if obligation && fee.succeeded_at > (saved_cutoff || obligation.billing_at)
    end

    # A rate change can split coverage after the regroup was scheduled.
    def saved_regroup_cutoff(started_at)
      fee.contract_rate_card.billing_operations.periodic
        .where(organization_id: fee.organization_id, customer_id: fee.contract.customer_id,
          action_type: "regroup_paid_fees", cancelled_at: nil, coverage_started_at: ..started_at)
        .where("coverage_ended_at > ?", started_at)
        .maximum(:billing_at)
    end

    def eligible_contract_rate_card
      return unless fee.invoiceable_type == Product.polymorphic_name

      organization_id = fee.organization_id
      @eligible_contract_rate_card ||= ContractRateCard.priced.includes(rate_card: {product: :billable_metric}, contract: :customer)
        .preload(rate_phases: :rate_override)
        .merge(Contract.eligible_for_billing(Time.current))
        .where(
          contracts: {organization_id:},
          customers: {organization_id:, deleted_at: nil},
          rate_cards: {organization_id:, product_id: fee.invoiceable_id, regroup_paid_fees: :invoice}
        )
        .find_by(organization_id:, contract_id: fee.contract_id, id: fee.contract_rate_card_id)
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

    def create_operation(contract_rate_card, obligation, window)
      segment = obligation.segment_at(window.begin)
      # A recovery must not reach into the next segment or extend the original fee window.
      recovery_segment = segment.with(started_at: window.begin, ended_at: [window.end, segment.ended_at].min)
      recovery = obligation.with(segments: [recovery_segment])
      CreateService.call!(contract_rate_card:, action_type: "regroup_paid_fees", reason: :late_payment,
        planned_operation: Schedule::PlannedOperation.new(obligation: recovery, billing_at: fee.succeeded_at))
    end
  end
end
