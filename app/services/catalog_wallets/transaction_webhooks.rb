# frozen_string_literal: true

module CatalogWallets
  module TransactionWebhooks
    # A payment can settle or fail before the worker runs. Render the entry under the ledger lock.
    def self.enqueue_after_commit(webhook_type, wallet_transaction, subscriptions: {})
      return unless CatalogWallets::Webhooks.subscribed?(wallet_transaction.organization, webhook_type, cache: subscriptions)

      payload = ::V2::ContractWalletTransactionSerializer.new(wallet_transaction, webhook: true).serialize
      Webhooks.enqueue_payload_after_commit(webhook_type, wallet_transaction, payload)
    end
  end
end
