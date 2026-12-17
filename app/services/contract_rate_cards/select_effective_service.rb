# frozen_string_literal: true

module ContractRateCards
  # A contract can hold several versions of the card pricing the same product and product
  # filter, each taking over from its effective date. This picks, for each of them, the
  # version with the latest start on or before the timestamp, using each card's own calendar.
  class SelectEffectiveService < BaseService
    Result = BaseResult[:contract_rate_cards]

    def initialize(contract_rate_cards:, at:)
      @contract_rate_cards = contract_rate_cards
      @at = at
      super
    end

    def call
      result.contract_rate_cards = contract_rate_cards
        .group_by { |card| [card.contract_id, card.rate_card.product_id, card.rate_card.product_filter_id] }
        .filter_map { |_key, versions| effective_version(versions) }
      result
    end

    private

    attr_reader :contract_rate_cards, :at

    def effective_version(versions)
      selected = nil
      selected_key = nil
      versions.each do |card|
        started_at = card.effective_date_in_billing_timezone
        next if started_at > at

        key = [started_at, card.created_at, card.id]
        next if selected_key && (key <=> selected_key) <= 0

        selected = card
        selected_key = key
      end
      selected
    end
  end
end
