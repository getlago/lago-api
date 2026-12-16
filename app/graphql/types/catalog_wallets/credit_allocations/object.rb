# frozen_string_literal: true

module Types
  module CatalogWallets
    module CreditAllocations
      class Object < Types::BaseObject
        include ::V2::WalletCredits

        graphql_name "WalletCreditAllocation"
        description "A rule that grants credits to a wallet, each billing cycle or when its balance runs low"

        field :id, ID, null: false
        field :wallet_id, ID, null: false, method: :plan_wallet_id

        field :code, String, null: false
        field :trigger, Types::CatalogWallets::CreditAllocations::TriggerEnum, null: false

        field :product_code, String, null: true
        field :product_filter_code, String, null: true

        field :credit_amount, String, null: false, description: "Credits granted, as a decimal in the wallet currency"
        field :currency, Types::CurrencyEnum, null: false
        field :purchase_amount_cents, GraphQL::Types::BigInt, null: true
        field :threshold_credits, String, null: true, description: "Balance under which credits are granted, as a decimal in the wallet currency"

        field :billing_cycles, Integer, null: true
        field :invoice_requires_successful_payment, Boolean, null: true
        field :priority, Integer, null: false

        field :created_at, GraphQL::Types::ISO8601DateTime, null: false
        field :updated_at, GraphQL::Types::ISO8601DateTime, null: false

        delegate :currency, to: :wallet

        def credit_amount
          credits(object.credit_amount_cents, wallet.currency)
        end

        def threshold_credits
          if object.threshold_amount_cents.nil?
            nil
          else
            credits(object.threshold_amount_cents, wallet.currency)
          end
        end

        private

        def wallet
          dataloader.with(Sources::ActiveRecordAssociation, :plan_wallet).load(object)
        end
      end
    end
  end
end
