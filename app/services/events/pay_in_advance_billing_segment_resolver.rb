# frozen_string_literal: true

module Events
  class PayInAdvanceBillingSegmentResolver < BaseService
    Result = BaseResult[:billing_segments]

    def initialize(event:)
      @event = event
      super
    end

    def call
      unless organization.product_catalog_enabled? && billable_metric
        result.billing_segments = []
        return result
      end

      result.billing_segments = billing_segments
      result
    end

    private

    attr_reader :event

    delegate :billable_metric, :organization, to: :event

    def billing_segments
      cards = ContractRateCard
        .joins(:contract, rate_card: :product)
        .where(
          contracts: {external_id: event.external_subscription_id, status: Contract::BILLABLE_STATUSES},
          products: {billable_metric_id: billable_metric.id, product_type: :metered},
          organization_id: organization.id
        )
        .includes(:rate_card, contract: {customer: :billing_entity})
        .order(:effective_date, :created_at, :id)
        .to_a

      return [] if cards.empty?

      selected_cards = ContractRateCards::SelectEffectiveService.call!(contract_rate_cards: cards, at: event.timestamp).contract_rate_cards

      # An effective arrears replacement must supersede the older advance card.
      selected_cards.select! { |card| card.rate_card.advance? }

      return [] if selected_cards.empty?

      ActiveRecord::Associations::Preloader.new(
        records: selected_cards, associations: [{rate_card: :rates}, {rate_phases: :rate_override}]
      ).call

      pricing_unit_codes = selected_cards.filter_map { |card| card.rate_card.applied_pricing_unit_code }.uniq
      pricing_units = organization.pricing_units.where(code: pricing_unit_codes).index_by(&:code) if pricing_unit_codes.any?

      selected_cards.filter_map { |card| billing_segment_for(card, pricing_units || {}) }
    end

    def billing_segment_for(card, pricing_units)
      # A card starting on or after its contract's end has no schedule to bill.
      return if card.rate_card.rates.empty? || !card.starts_before_contract_end?

      schedule = Billing::RateCards::BuildScheduleService.call!(
        contract_rate_card: card
      ).schedule
      obligation = schedule.obligation_at(event.timestamp)
      return unless obligation

      segment = obligation.segments.find do |segment|
        (segment.started_at...segment.ended_at).cover?(event.timestamp)
      end

      return unless segment

      billing_segment = BillingSegments::BuildService.call!(
        contract_rate_card: card, **obligation.pricing_inputs_for(segment), pricing_units_by_code: pricing_units
      ).billing_segment
      billing_segment if billing_segment.usage_started_at <= event.timestamp
    end
  end
end
