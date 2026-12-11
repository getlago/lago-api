# frozen_string_literal: true

# Selects the fees that contribute to reported quantities, without changing priced fees.
class RateCardUsageReporting
  delegate :contract_rate_card, :obligation, :segments, :timestamp, to: :usage, private: true
  delegate :cycle_closing_units?, to: :contract_rate_card, private: true
  delegate :billable_metric, to: :obligation, private: true

  def initialize(usage)
    @usage = usage
  end

  def units = quantity_totals.fetch(:units)
  def events_count = quantity_totals.fetch(:events_count)
  def total_aggregated_units = quantity_totals.fetch(:total_aggregated_units)

  def quantity_totals
    totals = reduce { nil }.fetch(nil) { zero_quantities }
    # Fixed fees can represent prepaid or averaged units. Report the active quantity at the query time.
    if contract_rate_card.rate_card.product.fixed?
      segment = segments.find { timestamp.between?(it.started_at, it.ended_at) }
      totals[:units] = segment.billing_segment.units if segment&.billing_segment&.units
    end
    totals
  end

  def grouped_quantities
    reduce(&:grouped_by)
  end

  def with_usage_only
    preserve_boundaries = cycle_closing_units?
    source_segments = preserve_boundaries ? BillingSegments::CompatibleRuns.reached(segments, timestamp) : segments
    retained = source_segments.filter_map do |segment|
      # A zero weighted contribution can still carry a balance. An empty closing segment
      # must also remain a boundary so an earlier fee cannot become the reporting source.
      fees = segment.fees.select { |fee| fee.non_zero? || (fee.total_aggregated_units || 0).nonzero? }
      segment.with(fees:) if fees.any? || preserve_boundaries
    end
    usage.with(segments: retained)
  end

  private

  attr_reader :usage

  def reduce
    all_fees = usage.fees
    # Keep groups that have amounts even if neither quantity source covers them.
    groups = all_fees.each_with_object({}) { |fee, quantities| quantities[yield(fee)] ||= zero_quantities }
    units_fees, event_count_fees, balance_fees = fee_sources_for_totals(all_fees)
    units_fees.each { |fee| groups.fetch(yield(fee))[:units] += fee.units }
    event_count_fees.each { |fee| groups.fetch(yield(fee))[:events_count] += fee.events_count.to_i }
    balance_fees.each { |fee| groups.fetch(yield(fee))[:total_aggregated_units] += fee.total_aggregated_units || 0 }
    groups
  end

  def zero_quantities = {units: BigDecimal(0), events_count: 0, total_aggregated_units: BigDecimal(0)}

  def fee_sources_for_totals(all_fees)
    if cycle_closing_units?
      # Use the closing value once per run, but count every observation. For two fees in one run,
      # carried units of 10 and 10 report 10 units; event counts of 2 and 1 still report 3.
      closing_fees = BillingSegments::CompatibleRuns.closing_segments_at(segments, timestamp).flat_map(&:fees)
      [closing_fees, all_fees, closing_fees]
    elsif billable_metric&.recurring_balance?
      # For earlier and covering fees of (units, events, balance) = (6, 2, 9) and (10, 1, 10),
      # Sum and Unique Count report (10, 1, 10); Weighted Sum adds contributions and reports (16, 3, 10).
      balance_fees = fees_for_covering_segment
      units_fees = billable_metric.weighted_sum_agg? ? all_fees : balance_fees
      [units_fees, units_fees, balance_fees]
    else
      # Each fee contributes independently: (6, 2, 9) and (10, 1, 10) report (16, 3, 19).
      [all_fees, all_fees, all_fees]
    end
  end

  def fees_for_covering_segment
    covering = obligation.segment_at(timestamp)
    if covering
      segments.find { |segment| segment.started_at == covering.started_at }&.fees || []
    else
      []
    end
  end
end
