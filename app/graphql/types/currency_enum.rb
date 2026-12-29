# frozen_string_literal: true

module Types
  class CurrencyEnum < Types::BaseEnum
    graphql_name "CurrencyEnum"

    Currencies::ACCEPTED_CURRENCIES.each do |code, description|
      value code, description
    end
  end
end
