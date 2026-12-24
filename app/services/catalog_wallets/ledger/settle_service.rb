# frozen_string_literal: true

module CatalogWallets
  module Ledger
    class SettleService < BaseService
      Result = BaseResult[:wallet_transaction]

      def initialize(wallet_transaction:, new_entry: false, webhook_subscription_cache: {})
        @wallet_transaction = wallet_transaction
        @new_entry = new_entry
        @webhook_subscription_cache = webhook_subscription_cache
        super
      end

      def call
        return result.forbidden_failure!(code: "wallet_transaction_not_inbound") unless wallet_transaction.inbound?

        with_ledger_lock(wallet) do
          wallet_transaction.lock!("FOR NO KEY UPDATE")
          next if wallet_transaction.settled?

          wallet_transaction.update!(
            status: :settled,
            settled_at: Time.current,
            failed_at: nil,
            remaining_credit_amount_cents: wallet_transaction.credit_amount_cents
          )
          move_balance(wallet, by: wallet_transaction.credit_amount_cents, webhook_subscription_cache:)

          webhook_type = new_entry ? "contract_wallet_transaction.created" : "contract_wallet_transaction.updated"
          TransactionWebhooks.enqueue_after_commit(webhook_type, wallet_transaction, webhook_subscription_cache:)
        end

        result.wallet_transaction = wallet_transaction
        result
      end

      private

      attr_reader :wallet_transaction, :new_entry, :webhook_subscription_cache

      def wallet
        @wallet ||= wallet_transaction.catalog_wallet
      end
    end
  end
end
