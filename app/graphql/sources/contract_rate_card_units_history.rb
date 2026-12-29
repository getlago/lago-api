# frozen_string_literal: true

module Sources
  class ContractRateCardUnitsHistory < GraphQL::Dataloader::Source
    def fetch(cards)
      histories = ::ContractRateCards::UnitsHistory.for_display(cards)
      cards.map { histories.fetch(it.id) }
    end
  end
end
