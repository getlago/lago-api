# frozen_string_literal: true

# One rate card's obligation, priced segment by segment.
RateCardUsage = Data.define(:contract_rate_card, :obligation, :rate_phase, :segments, :timestamp) do
  def started_at = obligation.coverage_started_at
  def ended_at = BillingSegment.inclusive_end(obligation.segments.last.ended_at)

  def fees = segments.flat_map(&:fees)

  def units
    quantity_fees.sum(BigDecimal(0), &:units)
  end

  def events_count
    quantity_fees.sum { |fee| fee.events_count.to_i }
  end

  def total_aggregated_units
    balance_fees.sum(BigDecimal(0)) { |fee| fee.total_aggregated_units || 0 }
  end

  def grouped_quantities
    # Include groups that still have amounts even if neither reporting source covers them.
    quantities = fees.each_with_object({}) do |fee, groups|
      groups[fee.grouped_by] ||= {units: BigDecimal(0), events_count: 0, total_aggregated_units: BigDecimal(0)}
    end
    segments_by_start = segments.index_by(&:started_at)

    quantity_fees(segments_by_start:).each do |fee|
      group = quantities.fetch(fee.grouped_by)
      group[:units] += fee.units
      group[:events_count] += fee.events_count.to_i
    end

    balance_fees(segments_by_start:).each do |fee|
      quantities.fetch(fee.grouped_by)[:total_aggregated_units] += fee.total_aggregated_units || 0
    end

    quantities
  end

  def amount_cents
    fees.sum(&:amount_cents)
  end

  def taxes_amount_cents
    fees.sum(&:taxes_amount_cents)
  end

  # A cycle has one phase: its segments can use different catalog rates, but share one rate source.
  def rate_source
    obligation.cycle.phase.rate_override ? "phase_override" : "rate"
  end

  private

  def quantity_fees(...) = fees_for(obligation.quantity_segments_at(timestamp), ...)

  def balance_fees(...) = fees_for(obligation.balance_segments_at(timestamp), ...)

  def fees_for(raw_segments, segments_by_start: segments.index_by(&:started_at))
    raw_segments.flat_map { |raw| segments_by_start[raw.started_at]&.fees || [] }
  end
end
