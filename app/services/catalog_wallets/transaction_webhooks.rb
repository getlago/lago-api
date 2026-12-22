# frozen_string_literal: true

module CatalogWallets
  module TransactionWebhooks
    # A payment can settle or fail before the worker runs. Render the entry under the ledger lock.
    def self.enqueue_after_commit(webhook_type, wallet_transaction)
      organization = wallet_transaction.organization
      return unless organization.product_catalog_enabled? && organization.catalog_wallets_enabled?
      return unless organization.webhook_endpoints.listening_to(webhook_type).exists?

      # Metadata can contain keys reserved by Active Job, so pass the rendered body as JSON.
      payload = ::V2::ContractWalletTransactionSerializer.new(wallet_transaction, webhook: true).serialize
      SendWebhookJob.perform_after_commit(webhook_type, wallet_transaction, {payload: payload.to_json})
    end
  end
end
