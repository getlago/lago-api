# frozen_string_literal: true

module CatalogWallets
  module TransactionWebhooks
    # A payment can settle or fail before the worker runs. Render the entry under the ledger lock.
    def self.enqueue_after_commit(webhook_type, wallet_transaction)
      return unless CatalogWallets::Webhooks.subscribed?(wallet_transaction.organization, webhook_type)

      # Metadata can contain keys reserved by Active Job, so pass the rendered body as JSON.
      payload = ::V2::ContractWalletTransactionSerializer.new(wallet_transaction, webhook: true).serialize
      SendWebhookJob.perform_after_commit(webhook_type, wallet_transaction, {payload: payload.to_json})
    end
  end
end
