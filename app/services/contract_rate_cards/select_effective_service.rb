# frozen_string_literal: true

module ContractRateCards
  # A contract can hold several versions of the card pricing the same product and product
  # filter, each taking over from its effective date. This picks, for each of them, the
  # version effective on the given date: the latest that started on or before it.
  class SelectEffectiveService < BaseService
    Result = BaseResult[:contract_rate_cards]

    def initialize(contract_rate_cards:, date:)
      @contract_rate_cards = contract_rate_cards
      @date = date
      super
    end

    def call
      result.contract_rate_cards = contract_rate_cards
        .group_by { |card| [card.contract_id, card.rate_card.product_id, card.rate_card.product_filter_id] }
        .filter_map { |_key, versions| effective_version(versions) }
      result
    end

    private

    attr_reader :contract_rate_cards, :date

    def effective_version(versions)
      selected = nil
      selected_key = nil
      versions.each do |card|
        effective_date = card.effective_date
        next if effective_date > date

        key = [effective_date, card.created_at, card.id]
        next if selected_key && (key <=> selected_key).negative?

        selected = card
        selected_key = key
      end
      selected
    end
  end
end
