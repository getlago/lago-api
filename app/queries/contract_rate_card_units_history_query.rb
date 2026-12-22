# frozen_string_literal: true

class ContractRateCardUnitsHistoryQuery < BaseQuery
  Result = BaseResult[:histories]

  def initialize(organization:, contract_rate_cards:, from: nil, billing_only: false)
    @billing_only = billing_only
    @from = from
    @contract_rate_cards = contract_rate_cards
    super(organization:)
  end

  def call
    cards = contract_rate_cards.select { |card| card.organization_id == organization.id }
    metered = []
    if billing_only
      ActiveRecord::Associations::Preloader.new(records: cards, associations: {rate_card: :product}).call
      cards, metered = cards.partition { it.rate_card.product.fixed? }
    end
    preload_associations(cards)
    start = (from == :display_time) ? cards.map(&:units_display_time).min : from
    changes = changes_by_card(cards, from: start)

    result.histories = cards.to_h do |card|
      [card.id, build_history(card, changes.fetch(card.id, []))]
    end
    metered.each { |card| result.histories[card.id] = ContractRateCards::UnitsHistory.empty }
    result
  end

  private

  attr_reader :contract_rate_cards, :from, :billing_only

  def preload_associations(cards)
    ActiveRecord::Associations::Preloader.new(records: cards, associations: [:terms, {contract: :customer}]).call
    preload_billing_entities(cards)
    preload_schedule_inputs(cards)
  end

  def preload_billing_entities(cards)
    customers = cards.filter_map { |card| card.contract.customer unless card.billing_timezone }
    customers.select! { |customer| customer.timezone.blank? }
    ActiveRecord::Associations::Preloader.new(records: customers.uniq, associations: :billing_entity).call
  end

  def preload_schedule_inputs(cards)
    scheduled_cards = cards.select { |card| card.terms.any?(&:next_billing_cycle?) }
    ActiveRecord::Associations::Preloader.new(
      records: scheduled_cards,
      associations: [{rate_phases: :rate_override}, {rate_card: [:rates, :product]}]
    ).call
  end

  def build_history(card, changes)
    units_changes = changes.map { |_, timestamp, units| [timestamp, units] }
    ContractRateCards::UnitsHistory.new(terms: card.terms, changes: units_changes, schedule: schedule_for(card))
  end

  def schedule_for(card)
    if card.terms.any?(&:next_billing_cycle?) && card.rate_card.rates.any?
      Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule
    end
  end

  def changes_by_card(cards, from:)
    ids = cards.filter_map(&:id)
    changes = BillingOperation.units_changes.where(organization:, contract_rate_card_id: ids)
    if from
      # Keep the quantity in force at the start of the window, even if it was set in an earlier cycle.
      previous = changes.where(billing_at: ...from)
        .select("DISTINCT ON (contract_rate_card_id) billing_operations.id")
        .order(:contract_rate_card_id, billing_at: :desc)
      changes = changes.where(billing_at: from..).or(changes.where(id: previous))
    end

    changes.order(:contract_rate_card_id, :billing_at)
      .pluck(:contract_rate_card_id, :billing_at, :units)
      .group_by(&:first)
  end
end
