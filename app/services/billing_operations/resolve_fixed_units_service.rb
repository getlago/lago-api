# frozen_string_literal: true

module BillingOperations
  class ResolveFixedUnitsService < BaseService
    Result = BaseResult[:inputs]
    UnitsInterval = Data.define(:started_at, :ended_at, :units) do
      def as_json(*)
        {started_at: started_at.iso8601(6), ended_at: ended_at.iso8601(6), units: units.to_s}
      end
    end
    private_constant :UnitsInterval

    def initialize(contract_rate_card:, obligation:, history: nil)
      @contract_rate_card = contract_rate_card
      @obligation = obligation
      @history = history
      super
    end

    def call
      result.inputs = {}
      return result unless contract_rate_card.rate_card.product.fixed?

      result.inputs = obligation.segments.index_with do |segment|
        if contract_rate_card.rate_card.advance?
          {units: history.units_at(segment.started_at) || 0.to_d}
        else
          arrears_inputs(segment)
        end
      end
      result
    end

    private

    attr_reader :contract_rate_card, :obligation

    def history
      @history ||= ContractRateCards::UnitsHistory.for(contract_rate_card, from: obligation.coverage_started_at)
    end

    def arrears_inputs(segment)
      intervals = units_intervals(segment)
      inputs = {units: intervals.last.units, units_intervals: intervals}
      return inputs unless obligation.terms.prorated && intervals.many?

      duration = elapsed_seconds(segment.started_at, segment.ended_at)
      units = intervals.sum { |interval| interval.units * elapsed_seconds(interval.started_at, interval.ended_at) / duration }
      inputs.merge(units:)
    end

    def units_intervals(segment)
      changes = history.units_by_timestamp.keys.select { it > segment.started_at && it < segment.ended_at }
      units = history.units_at(segment.started_at) || 0.to_d
      [segment.started_at, *changes, segment.ended_at].each_cons(2).map do |start, finish|
        units = history.units_by_timestamp.fetch(start, units)
        UnitsInterval.new(started_at: start, ended_at: finish, units:)
      end
    end

    def elapsed_seconds(from, to)
      (to.to_r - from.to_r).to_d(30)
    end
  end
end
