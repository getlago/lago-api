# frozen_string_literal: true

module Types
  module ContractWalletTransactions
    class VoidInput < BaseInputObject
      graphql_name "VoidContractWalletTransactionInput"
      description "Void contract wallet transaction input arguments"

      argument :id, ID, required: true

      argument :credit_amount,
        String,
        required: false,
        description: "Credits to void, as a decimal in the wallet currency. Omit to void the whole remainder."
      argument :external_id, String, required: true
    end
  end
end
