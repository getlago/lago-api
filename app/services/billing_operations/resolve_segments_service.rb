# frozen_string_literal: true

module BillingOperations
  # Resolves a persisted operation's slices in its stored cycle without changing its identity.
  class ResolveSegmentsService < BaseService
    Result = BaseResult[:billing_segments, :pricing_inputs]

    def initialize(operation:, pricing_units_by_code: nil, units_histories: {})
      @operation = operation
      @pricing_units_by_code = pricing_units_by_code
      @units_histories = units_histories
      super
    end

    def call
      if operation.units_change? && !operation.contract_rate_card.needs_reconciliation?
        result.billing_segments = []
        result.pricing_inputs = []
        return result
      end

      result.billing_segments = operation.segments.map do |row|
        segment = BillingSegments::BuildService.call!(
          contract_rate_card: operation.contract_rate_card, rate_card_rate: row.rate_card_rate, rate_override: row.rate_override,
          started_at: row.started_at, ended_at: row.ended_at, cycle_started_at: operation.target_cycle_started_at,
          billing_at: operation.billing_at, proration_ratio: row.proration_ratio, pricing_units_by_code:
        ).billing_segment
        if operation.contract_rate_card.product.fixed?
          segment.units = row.units || operation.contract_rate_card.terms.first&.units || 0.to_d
          segment.prepaid_units = row.prepaid_units
          segment.units_intervals = row.units_intervals
        end
        segment
      end
      if operation.contract_rate_card.product.fixed? && !operation.processed_at && result.billing_segments.any?
        unless operation.contract_rate_card.rate_card.rates.empty?
          schedule = Billing::RateCards::BuildScheduleService.call!(contract_rate_card: operation.contract_rate_card).schedule
          cycle = schedule.obligations_for_cycle(operation.target_cycle_started_at).first&.cycle
        end
        quantities = ResolveFixedUnitsService.call!(segments: result.billing_segments, cycle:, operation:, units_histories:)
        result.billing_segments = quantities.segments
        result.pricing_inputs = quantities.pricing_inputs
      end
      result
    rescue BaseService::FailedResult => error
      result.fail_with_error!(error)
    end

    private

    attr_reader :operation, :pricing_units_by_code, :units_histories
  end
end
