# frozen_string_literal: true

module BillingOperations
  class ResolveReconciliationUnitsService < BaseService
    Result = BaseResult[:inputs]

    def initialize(operation:, obligation:, history: nil)
      @operation = operation
      @obligation = obligation
      @history = history
      super
    end

    def call
      result.inputs = {}
      if previous_operations.any? { |previous| missing_quantities?(previous) }
        return result.single_validation_failure!(field: :operation, error_code: "missing_saved_units")
      end

      result.inputs = obligation.segments.index_with { |segment| adjustment_inputs(segment) }
      result
    end

    private

    attr_reader :operation, :obligation

    delegate :contract_rate_card, to: :operation

    def history
      @history ||= ContractRateCards::UnitsHistory.for(contract_rate_card)
    end

    def adjustment_inputs(segment)
      quantities = previous_operations.flat_map do |previous|
        previous.segments.filter_map { |row| row.units if (row.started_at...row.ended_at).cover?(segment.started_at) }
      end
      prepaid = quantities.max || 0.to_d
      # A later scheduled increase buys its extra units when it takes effect.
      # Keep any higher quantity already paid for this segment.
      covered_or_requested = [prepaid, operation.units].max
      units = history.units_at(segment.started_at)&.clamp(..covered_or_requested)
      {units:, prepaid_units: prepaid,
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
        renewals = scope.fixed_advance_renewals.where(billing_at: ..operation.billing_at)
        changes = operation.reconciliations.units_changes.where(cancelled_at: nil, billing_at: ...operation.billing_at).unscope(:order)
        renewals.or(changes).includes(:segments).to_a
      end
    end
  end
end
