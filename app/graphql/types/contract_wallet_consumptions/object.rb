# frozen_string_literal: true

module Types
  module ContractWalletConsumptions
    class Object < Types::BaseObject
      include ::V2::WalletCredits

      graphql_name "ContractWalletConsumption"
      description "Credits of an inbound contract wallet entry spent by an outbound entry"

      dataload_association :inbound_transaction, :outbound_transaction

      delegate :invoice_id, to: :outbound_transaction
      delegate :currency, to: :wallet

      field :id, ID, null: false
      field :wallet_id, ID, null: false

      field :inbound_transaction, Types::ContractWalletTransactions::Object, null: false
      field :outbound_transaction, Types::ContractWalletTransactions::Object, null: false

      field :fee_id, ID, null: true
      field :invoice_id, ID, null: true

      field :credit_amount, String, null: false, description: "Credits spent, as a decimal in the wallet currency"
      field :credit_amount_cents, GraphQL::Types::BigInt, null: false
      field :currency, Types::CurrencyEnum, null: false

      field :created_at, GraphQL::Types::ISO8601DateTime, null: false

      def wallet_id = inbound_transaction.catalog_wallet_id

      def credit_amount
        credits(object.credit_amount_cents, currency)
      end

      private

      def wallet
        dataloader.with(Sources::ActiveRecordAssociation, :catalog_wallet).load(inbound_transaction)
      end
    end
  end
end
