# frozen_string_literal: true

module BillingOperations
  class ResolveReconciliationUnitsService < BaseService
    Result = BaseResult[:inputs]
    SavedSegment = Data.define(:action_type, :started_at, :ended_at, :units, :proration_ratio)
    Coverage = Data.define(:units, :renewal)
    private_constant :SavedSegment, :Coverage

    def initialize(operation:, obligation:, history: nil)
      @operation = operation
      @obligation = obligation
      @history = history
      super
    end

    def call
      result.inputs = {}
      # The overlap query cannot tell which units were prepaid if a legacy renewal has no bounds.
      return missing_saved_units if previous_renewals.missing_coverage.exists?

      rows = saved_segments
      return missing_saved_units if rows.any? { it.units.nil? }

      each_adjustment(coverage_by_start(rows)) do |segment, coverage|
        result.inputs[segment] = adjustment_inputs(segment, coverage)
      end
      result
    end

    private

    attr_reader :operation, :obligation

    delegate :contract_rate_card, to: :operation

    def history
      @history ||= ContractRateCards::UnitsHistory.for(contract_rate_card, from: obligation.coverage_started_at)
    end

    def saved_segments
      from = obligation.coverage_started_at
      to = obligation.coverage_ended_at
      # Earlier adjustments covering the same remaining window contribute only their maximum.
      # Renewals keep their original start and ratio for proration.
      window_start = Arel.sql(<<~SQL, from)
        CASE WHEN action_type = 'renew_fixed_advance' THEN started_at
          ELSE GREATEST(started_at, ?) END AS window_start
      SQL
      renewal_ratio = Arel.sql("CASE WHEN action_type = 'renew_fixed_advance' THEN proration_ratio END AS renewal_ratio")
      # Keep the outer join so an overlapping operation with no saved rows fails validation.
      previous_operations.where("coverage_started_at < ? AND coverage_ended_at > ?", to, from)
        .left_joins(:segments)
        .where("billing_operation_segments.id IS NULL OR (started_at < ? AND ended_at > ?)", to, from)
        .where("processed_at IS NULL OR invoice_id IS NOT NULL OR billing_operation_segments.units IS NOT NULL")
        .group(:action_type, "window_start", "billing_operation_segments.ended_at", "renewal_ratio")
        .pluck(:action_type, window_start, "billing_operation_segments.ended_at",
          Arel.sql("CASE WHEN EVERY(billing_operation_segments.units IS NOT NULL) THEN MAX(billing_operation_segments.units) END"), renewal_ratio)
        .map { |values| SavedSegment.new(*values) }
    end

    def missing_saved_units
      result.single_validation_failure!(field: :operation, error_code: "missing_saved_units")
    end

    def previous_renewals
      contract_rate_card.billing_operations.fixed_advance_renewals.where(organization_id: operation.organization_id,
        target_cycle_started_at: operation.target_cycle_started_at, cancelled_at: nil, billing_at: ..operation.billing_at)
    end

    def previous_operations
      changes = operation.reconciliations.units_adjustments.where(cancelled_at: nil, billing_at: ...operation.billing_at).unscope(:order)
      previous_renewals.or(changes)
    end

    # A deleted price can leave a prepaid quantity that expires inside a live segment.
    # Compute each change in coverage once, even when several prices share it.
    def coverage_by_start(rows)
      from = obligation.coverage_started_at
      starts = rows.group_by { |row| [row.started_at, from].max }
      ends = rows.map(&:ended_at).select { it < obligation.coverage_ended_at }
      active = []
      coverage = {}
      previous = nil
      (starts.keys | ends | [from]).sort.each do |at|
        active.reject! { it.ended_at <= at }
        active.concat(starts.fetch(at, []))
        current = Coverage.new(active.map(&:units).max || 0.to_d, active.find { it.action_type == "renew_fixed_advance" })
        coverage[at] = current if current != previous
        previous = current
      end
      coverage
    end

    def each_adjustment(coverage)
      boundaries = coverage.keys
      index = 0
      obligation.segments.each do |segment|
        from = segment.started_at
        while from < segment.ended_at
          index += 1 while boundaries[index + 1] && boundaries[index + 1] <= from
          to = segment.ended_at
          # With proration off, each live price is charged in full only once.
          to = [to, boundaries[index + 1]].min if obligation.terms.prorated && boundaries[index + 1]
          yield segment.with(started_at: from, ended_at: to), coverage.fetch(boundaries[index])
          from = to
        end
      end
    end

    def adjustment_inputs(segment, coverage)
      ratio = obligation.terms.prorated ? adjustment_ratio(segment, coverage.renewal) : 1.to_d
      if operation.contract_termination?
        # The new renewal can already include the increase. Never lose coverage recorded on the original.
        {units: segment.units, prepaid_units: [segment.prepaid_units, coverage.units].max, proration_ratio: ratio}
      else
        # A later scheduled increase buys its extra units when it takes effect.
        covered_or_requested = [coverage.units, operation.units].max
        units = history.units_at(segment.started_at)&.clamp(..covered_or_requested)
        {units:, prepaid_units: coverage.units, proration_ratio: ratio}
      end
    end

    def adjustment_ratio(segment, coverage)
      # Retain the renewal's calendar proration and buy only the fraction
      # of its saved coverage remaining at the exact change time.
      if coverage
        coverage.proration_ratio * elapsed_seconds(segment.started_at, segment.ended_at) / elapsed_seconds(coverage.started_at, coverage.ended_at)
      else
        obligation.adjustment_proration_ratio_for(segment)
      end
    end

    def elapsed_seconds(from, to)
      (to.to_r - from.to_r).to_d(30)
    end
  end
end
