# frozen_string_literal: true

module Types
  module ContractWalletTransactions
    class DirectionEnum < Types::BaseEnum
      graphql_name "ContractWalletTransactionDirectionEnum"

      ::CatalogWalletTransaction::DIRECTIONS.each_value do |direction|
        value direction
      end
    end
  end
end
