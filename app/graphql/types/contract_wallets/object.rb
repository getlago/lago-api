# frozen_string_literal: true

module Types
  module ContractWallets
    class Object < Types::BaseObject
      graphql_name "ContractWallet"
      description "A wallet of a contract, holding prepaid credits"

      dataload_association :contract

      field :id, ID, null: false

      field :balance_cents, GraphQL::Types::BigInt, null: false
      # The balance until the first ongoing balance sync, as REST.
      field :ongoing_balance_cents, GraphQL::Types::BigInt, null: false, method: :current_ongoing_balance_cents

      field :contract, Types::Contracts::Object, null: false

      include Types::CatalogWallets::SettingsFields
    end
  end
end
