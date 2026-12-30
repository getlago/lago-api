# frozen_string_literal: true

module Types
  module ContractWalletTransactions
    class Object < Types::BaseObject
      include ::V2::WalletCredits

      graphql_name "ContractWalletTransaction"
      description "An entry of a contract wallet: credits in (top-up, grant, invoice void) or out (invoice application, void)"

      dataload_association :credit_allocation

      delegate :currency, to: :wallet

      field :id, ID, null: false
      # Invoice applications and grants have no external id.
      field :external_id, String, null: true

      field :wallet, Types::ContractWallets::Object, null: false
      field :wallet_id, ID, null: false, method: :catalog_wallet_id

      field :credit_allocation_code, String, null: true
      field :credit_allocation_deleted_at, GraphQL::Types::ISO8601DateTime, null: true
      field :credit_allocation_id, ID, null: true

      field :allocation_type, Types::CatalogWallets::CreditAllocations::TriggerEnum, null: true
      field :direction, Types::ContractWalletTransactions::DirectionEnum, null: false
      field :reason, Types::ContractWalletTransactions::ReasonEnum, null: false
      field :status, Types::ContractWalletTransactions::StatusEnum, null: false

      field :credit_amount, String, null: false, description: "Credits of the entry, as a decimal in the wallet currency"
      field :credit_amount_cents, GraphQL::Types::BigInt, null: false
      field :currency, Types::CurrencyEnum, null: false
      field :invoice_requires_successful_payment, Boolean, null: true,
        description: "For a paid top-up, whether its invoice waits for a successful payment. Null for other entries."
      field :priority, Integer, null: true, method: :spending_priority, description: "Spending priority of an inbound entry. Null for an outbound entry."
      field :purchase_amount_cents, GraphQL::Types::BigInt, null: true
      field :remaining_credit_amount, String, null: true, description: "Credits left to spend, as a decimal in the wallet currency"
      field :remaining_credit_amount_cents, GraphQL::Types::BigInt, null: true

      field :invoice, Types::Invoices::Object, null: true
      field :metadata, [Types::Metadata::Object], null: true

      field :created_at, GraphQL::Types::ISO8601DateTime, null: false
      field :failed_at, GraphQL::Types::ISO8601DateTime, null: true
      field :settled_at, GraphQL::Types::ISO8601DateTime, null: true
      field :updated_at, GraphQL::Types::ISO8601DateTime, null: false

      def wallet
        dataloader.with(Sources::ActiveRecordAssociation, :catalog_wallet).load(object)
      end

      # The association keeps a removed allocation, so its code still resolves.
      def credit_allocation_code
        credit_allocation&.code
      end

      def credit_allocation_deleted_at
        credit_allocation&.deleted_at
      end

      def credit_amount
        credits(object.credit_amount_cents, currency)
      end

      def remaining_credit_amount
        if object.remaining_credit_amount_cents.nil?
          nil
        else
          credits(object.remaining_credit_amount_cents, currency)
        end
      end

      def invoice
        invoice = dataloader.with(Sources::ActiveRecordAssociation, :invoice).load(object)
        invoice&.visible? ? invoice : nil
      end

      def metadata
        dataloader.with(Sources::ActiveRecordAssociation, :metadata).load(object)&.value
      end
    end
  end
end
