# frozen_string_literal: true

module Types
  module ContractWalletTransactions
    class TopUpInput < BaseInputObject
      graphql_name "TopUpContractWalletInput"
      description "Top up contract wallet input arguments"

      argument :contract_wallet_id, ID, required: true

      argument :credit_amount, String, required: true, description: "Credits to add, as a decimal in the wallet currency"
      argument :external_id, String, required: true
      argument :ignore_top_up_limits, Boolean, required: false
      argument :invoice_requires_successful_payment,
        Boolean,
        required: false,
        description: "For a paid top-up, finalize its invoice only once the payment succeeds. Omit, null or false to finalize it before the payment"
      argument :metadata,
        [Types::Metadata::Input],
        required: false,
        description: "Omit or null for none, [] to store an empty set.",
        **Types::Metadata::Input::ARGUMENT_OPTIONS
      argument :priority, Integer, required: false
      argument :purchase_amount_cents,
        GraphQL::Types::BigInt,
        required: false,
        description: "Amount invoiced for the credits. Omit or 0 for a free top-up"
    end
  end
end
