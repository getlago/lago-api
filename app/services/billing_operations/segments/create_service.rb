# frozen_string_literal: true

module BillingOperations
  module Segments
    class CreateService < BaseService
      Result = BaseResult

      def initialize(operation:, obligation:, units_history: nil, inputs: nil)
        @inputs = inputs
        @operation = operation
        @obligation = obligation
        @units_history = units_history
        super
      end

      def call
        return result if operation.units_adjustment? && !contract_rate_card.needs_reconciliation?

        segments = operation.units_adjustment? ? inputs.keys : obligation.segments
        segments.each_with_index do |segment, position|
          attributes = {proration_ratio: obligation.proration_ratio_for(segment)}.merge(inputs.fetch(segment, {}))
          attributes[:units_intervals] = attributes[:units_intervals].map(&:as_json) if attributes[:units_intervals]
          operation.segments.create!(organization: contract_rate_card.organization, position:,
            started_at: segment.started_at, ended_at: segment.ended_at, rate_card_rate: segment.rate,
            rate_override: rate_override(segment), **attributes)
        end
        result
      end

      private

      attr_reader :operation, :obligation, :units_history

      delegate :contract_rate_card, to: :operation

      def inputs
        @inputs ||= fixed_units_inputs
      end

      def rate_override(segment)
        if operation.units_adjustment? && operation.contract_termination?
          segment.rate_override
        else
          obligation.cycle.phase.rate_override
        end
      end

      def fixed_units_inputs
        if operation.units_adjustment?
          ResolveReconciliationUnitsService.call!(operation:, obligation:, history: units_history).inputs
        else
          ResolveFixedUnitsService.call!(contract_rate_card:, obligation:, history: units_history).inputs
        end
      end
    end
  end
end
