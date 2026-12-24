# frozen_string_literal: true

module CatalogWallets
  module TransactionWebhooks
    # A payment can settle or fail before the worker runs. Render the entry under the ledger lock.
    def self.enqueue_after_commit(webhook_type, wallet_transaction, subscriptions: {})
      return unless CatalogWallets::Webhooks.subscribed?(wallet_transaction.organization, webhook_type, cache: subscriptions)

      Webhooks.enqueue_payloads_after_commit(webhook_type, [wallet_transaction], ::V2::ContractWalletTransactionSerializer)
    end
  end
end
