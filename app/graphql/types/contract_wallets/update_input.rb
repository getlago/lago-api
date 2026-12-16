# frozen_string_literal: true

module Types
  module ContractWallets
    class UpdateInput < BaseInputObject
      graphql_name "UpdateContractWalletInput"
      description "Update contract wallet input arguments"

      argument :id, ID, required: true

      argument :code, String, required: false
      argument :currency, Types::CurrencyEnum, required: false
      argument :invoice_display_name, String, required: false
      argument :metadata,
        [Types::Metadata::Input],
        required: false,
        description: "Replaces all pairs. Omit to keep them, [] to empty, null to remove.",
        **Types::Metadata::Input::ARGUMENT_OPTIONS
      argument :name, String, required: false
      argument :priority, Integer, required: false
      argument :scope,
        [Types::CatalogWallets::Scope::Input],
        required: false,
        description: "Replaces the list. Omit or null to keep it, [] to empty."
      argument :tax_application, Types::CatalogWallets::TaxApplicationEnum, required: false
      argument :tax_codes, [String], required: false, description: "Replaces the list. Omit or null to keep it, [] to empty."
      argument :top_up_max_amount_cents, GraphQL::Types::BigInt, required: false
      argument :top_up_min_amount_cents, GraphQL::Types::BigInt, required: false
    end
  end
end
