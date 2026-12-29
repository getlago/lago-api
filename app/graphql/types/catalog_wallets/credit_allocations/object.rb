# frozen_string_literal: true

module Types
  module CatalogWallets
    module CreditAllocations
      class Object < Types::BaseObject
        include ::V2::WalletCredits

        graphql_name "WalletCreditAllocation"
        description "A rule that grants credits to a wallet, each billing cycle or when its balance runs low"

        field :id, ID, null: false
        field :wallet_id, ID, null: false

        field :code, String, null: false
        field :trigger, Types::CatalogWallets::CreditAllocations::TriggerEnum, null: false

        field :product_code, String, null: true
        field :product_filter_code, String, null: true

        field :credit_amount, String, null: false, description: "Credits granted, as a decimal in the wallet currency"
        field :currency, Types::CurrencyEnum, null: false
        field :purchase_amount_cents, GraphQL::Types::BigInt, null: true
        field :threshold_credits, String, null: true, description: "Balance under which credits are granted, as a decimal in the wallet currency"

        field :billing_cycles, Integer, null: true
        field :granted_billing_cycles,
          Integer,
          null: true,
          description: "Contract wallets only: billing cycles granted so far, settled or pending. Null for an ongoing_balance allocation and for a plan wallet template."
        field :invoice_requires_successful_payment, Boolean, null: true
        field :priority, Integer, null: false
        field :remaining_billing_cycles,
          Integer,
          null: true,
          description: "Contract wallets only: billing cycles left to grant. Null when unlimited, for an ongoing_balance allocation and for a plan wallet template."

        field :created_at, GraphQL::Types::ISO8601DateTime, null: false
        field :updated_at, GraphQL::Types::ISO8601DateTime, null: false

        delegate :currency, to: :wallet

        def wallet_id = plan_credit_allocation? ? object.plan_wallet_id : object.catalog_wallet_id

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

        # Counted in one grouped query per page when the list did not select the count with the rows.
        def granted_billing_cycles
          if plan_credit_allocation? || object.ongoing_balance?
            nil
          elsif object.has_attribute?(:granted_billing_cycles)
            object.granted_billing_cycles
          else
            dataloader.with(Sources::CountByForeignKey, ::CatalogWalletTransaction, :credit_allocation_id, :counted_grants).load(object.id)
          end
        end

        def remaining_billing_cycles
          plan_credit_allocation? ? nil : object.remaining_billing_cycles(granted_billing_cycles)
        end

        private

        def plan_credit_allocation? = object.is_a?(::PlanWalletCreditAllocation)

        def wallet
          dataloader.with(Sources::ActiveRecordAssociation, plan_credit_allocation? ? :plan_wallet : :catalog_wallet).load(object)
        end
      end
    end
  end
end
