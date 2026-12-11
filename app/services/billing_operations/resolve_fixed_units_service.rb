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

    def initialize(contract_rate_card:, obligation:, operation: nil, history: nil)
      @contract_rate_card = contract_rate_card
      @obligation = obligation
      @operation = operation
      @history = history
      super
    end

    def call
      result.inputs = {}
      if operation&.units_change? && previous_operations.any? { |previous| missing_quantities?(previous) }
        return result.single_validation_failure!(field: :operation, error_code: "missing_saved_units")
      end

      result.inputs = obligation.segments.index_with do |segment|
        if operation&.units_change?
          adjustment_inputs(segment)
        elsif contract_rate_card.rate_card.advance?
          {units: history.units_at(segment.started_at) || 0.to_d}
        else
          arrears_inputs(segment)
        end
      end
      result
    end

    private

    attr_reader :contract_rate_card, :obligation, :operation

    def history
      @history ||= ContractRateCards::UnitsHistory.for(contract_rate_card)
    end

    def arrears_inputs(segment)
      intervals = units_intervals(segment)
      inputs = {units: intervals.last.units, units_intervals: intervals.map(&:as_json)}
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

    def adjustment_inputs(segment)
      quantities = previous_operations.flat_map do |previous|
        previous.segments.filter_map { |row| row.units if (row.started_at...row.ended_at).cover?(segment.started_at) }
      end
      {units: history.units_at(segment.started_at), prepaid_units: quantities.max || 0.to_d,
       proration_ratio: obligation.terms.prorated ? adjustment_ratio(segment) : 1.to_d}
    end

    def adjustment_ratio(segment)
      # Retain the renewal's calendar proration and buy only the fraction
      # of its saved coverage remaining at the exact change time.
      coverage = renewal_segments.find { |row| row.started_at <= segment.started_at && row.ended_at >= segment.ended_at }
      if coverage
        coverage.proration_ratio * elapsed_seconds(segment.started_at, segment.ended_at) / elapsed_seconds(coverage.started_at, coverage.ended_at)
      else
        window = obligation.cycle.calendar.interval_containing(segment.started_at)
        elapsed_seconds(segment.started_at, segment.ended_at) / elapsed_seconds(window.begin, window.end)
      end
    end

    def renewal_segments
      @renewal_segments ||= previous_operations.select { it.action_type == "renew_fixed_advance" }.flat_map(&:segments)
    end

    def elapsed_seconds(from, to)
      (to.to_r - from.to_r).to_d(30)
    end

    def missing_quantities?(previous)
      return false if previous.processed_at && !previous.invoice_id

      previous.segments.empty? || previous.segments.any? { it.units.nil? }
    end

    def previous_operations
      @previous_operations ||= begin
        scope = contract_rate_card.billing_operations.where(organization_id: operation.organization_id,
          target_cycle_started_at: operation.target_cycle_started_at, cancelled_at: nil)
        renewals = scope.periodic.where(action_type: "renew_fixed_advance", billing_at: ..operation.billing_at)
        changes = operation.reconciliations.units_changes.where(cancelled_at: nil, billing_at: ...operation.billing_at).unscope(:order)
        renewals.or(changes).includes(:segments).to_a
      end
    end
  end
end
