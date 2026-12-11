# frozen_string_literal: true

module BillingOperations
  class SaveSegmentsService < BaseService
    Result = BaseResult

    def initialize(operation:, obligation:, units_history: nil, inputs: nil)
      @inputs = inputs
      @operation = operation
      @obligation = obligation
      @units_history = units_history
      super
    end

    def call
      return result if operation.units_change? && !contract_rate_card.needs_reconciliation?

      obligation.segments.each_with_index do |segment, position|
        attributes = {proration_ratio: obligation.proration_ratio_for(segment)}.merge(inputs.fetch(segment, {}))
        operation.segments.create!(organization: contract_rate_card.organization, position:,
          started_at: segment.started_at, ended_at: segment.ended_at, rate_card_rate: segment.rate,
          rate_override: obligation.cycle.phase.rate_override, **attributes)
      end
      result
    end

    private

    attr_reader :operation, :obligation, :units_history

    delegate :contract_rate_card, to: :operation

    def inputs
      @inputs ||= fixed_units_inputs
    end

    def fixed_units_inputs
      return {} unless contract_rate_card.rate_card.product.fixed?

      if operation.units_change?
        ResolveReconciliationUnitsService.call!(operation:, obligation:, history: units_history).inputs
      else
        ResolveFixedUnitsService.call!(contract_rate_card:, obligation:, history: units_history).inputs
      end
    end
  end
end
