# frozen_string_literal: true

module Types
  module ContractWalletTransactions
    class StatusEnum < Types::BaseEnum
      graphql_name "ContractWalletTransactionStatusEnum"

      ::CatalogWalletTransaction::STATUSES.each_value do |status|
        value status
      end
    end
  end
end
