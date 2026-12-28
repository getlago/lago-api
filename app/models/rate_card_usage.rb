# frozen_string_literal: true

# One rate card's obligation, with fees attached to the segments that price them.
RateCardUsage = Data.define(:contract_rate_card, :obligation, :rate_phase, :segments, :timestamp) do
  def started_at = obligation.coverage_started_at
  def usage_started_at = segments.first.usage_started_at
  def ended_at = BillingSegment.inclusive_end(obligation.segments.last.ended_at)

  def fees = segments.flat_map(&:fees)

  delegate :units, :events_count, :total_aggregated_units, :quantity_totals, :grouped_quantities, :with_usage_only, to: :reporting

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

  def reporting = RateCardUsageReporting.new(self)
end
