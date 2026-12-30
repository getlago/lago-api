# frozen_string_literal: true

module Types
  module ContractWallets
    class CreateInput < BaseInputObject
      graphql_name "CreateContractWalletInput"
      description "Create contract wallet input arguments"

      argument :contract_id, ID, required: true

      argument :code, String, required: true
      argument :currency, Types::CurrencyEnum, required: true
      argument :invoice_display_name, String, required: false
      argument :metadata,
        [Types::Metadata::Input],
        required: false,
        description: "Omit or null for none, [] to store an empty set.",
        **Types::Metadata::Input::ARGUMENT_OPTIONS
      argument :name, String, required: false
      argument :priority, Integer, required: false
      argument :scope, [Types::CatalogWallets::Scope::Input], required: false
      argument :tax_application, Types::CatalogWallets::TaxApplicationEnum, required: false
      argument :tax_codes, [String], required: false
      argument :top_up_max_amount_cents, GraphQL::Types::BigInt, required: false
      argument :top_up_min_amount_cents, GraphQL::Types::BigInt, required: false
    end
  end
end
