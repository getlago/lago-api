# frozen_string_literal: true

module Types
  module ContractWalletTransactions
    class ReasonEnum < Types::BaseEnum
      graphql_name "ContractWalletTransactionReasonEnum"

      ::CatalogWalletTransaction::REASONS.each_value do |reason|
        value reason
      end
    end
  end
end
