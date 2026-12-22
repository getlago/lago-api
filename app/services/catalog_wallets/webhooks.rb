# frozen_string_literal: true

module CatalogWallets
  module Webhooks
    # Several entries can change the same balance in one transaction. Capture each change under the lock.
    def self.enqueue_after_commit(webhook_type, *wallets)
      return if wallets.empty? || !subscribed?(wallets.first.organization, webhook_type)

      if wallets.many?
        ActiveRecord::Associations::Preloader.new(
          records: wallets,
          associations: [*::V2::ContractWalletSerializer::WEBHOOK_PRELOADS, {organization: :webhook_endpoints}]
        ).call
      end

      wallets.each do |wallet|
        payload = ::V2::ContractWalletSerializer.new(wallet, webhook: true).serialize
        SendWebhookJob.perform_after_commit(webhook_type, wallet, {payload: payload.to_json})
      end
    end

    def self.subscribed?(organization, webhook_type)
      organization.product_catalog_enabled? && organization.catalog_wallets_enabled? &&
        organization.webhook_endpoints.listening_to(webhook_type).exists?
    end
  end
end
