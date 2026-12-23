# frozen_string_literal: true

module CatalogWallets
  module Webhooks
    # Several entries can change the same balance in one transaction. Capture each change under the lock.
    def self.enqueue_after_commit(webhook_type, *wallets, subscriptions: {})
      return if wallets.empty? || !subscribed?(wallets.first.organization, webhook_type, cache: subscriptions)

      if wallets.many?
        ActiveRecord::Associations::Preloader.new(
          records: wallets,
          associations: ::V2::ContractWalletSerializer::WEBHOOK_PRELOADS
        ).call
      end

      wallets.each do |wallet|
        payload = ::V2::ContractWalletSerializer.new(wallet, webhook: true).serialize
        enqueue_payload_after_commit(webhook_type, wallet, payload)
      end
    end

    # The subscription was checked before rendering. SendWebhookJob.perform_later would query endpoints again for every entry.
    def self.enqueue_payload_after_commit(webhook_type, record, payload)
      job = SendWebhookJob.new(webhook_type, record, {payload: payload.to_json})
      AfterCommitEverywhere.after_commit { job.enqueue }
    end

    def self.subscribed?(organization, webhook_type, cache: {})
      key = [organization.id, webhook_type]
      return cache[key] if cache.key?(key)

      cache[key] = organization.product_catalog_enabled? && organization.catalog_wallets_enabled? &&
        organization.webhook_endpoints.listening_to(webhook_type).exists?
    end
  end
end
