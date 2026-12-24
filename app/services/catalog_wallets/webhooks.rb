# frozen_string_literal: true

module CatalogWallets
  module Webhooks
    # Several entries can change the same balance in one transaction. Capture each change under the lock.
    def self.enqueue_after_commit(webhook_type, *wallets, webhook_subscription_cache: {})
      return if wallets.empty? || !subscribed?(wallets.first.organization, webhook_type, webhook_subscription_cache:)

      if wallets.many?
        ActiveRecord::Associations::Preloader.new(
          records: wallets,
          associations: ::V2::ContractWalletSerializer::WEBHOOK_PRELOADS
        ).call
      end

      enqueue_payloads_after_commit(webhook_type, wallets, ::V2::ContractWalletSerializer)
    end

    # The subscription was checked before rendering. SendWebhookJob.perform_later would query endpoints again for every entry.
    def self.enqueue_payloads_after_commit(webhook_type, records, serializer)
      includes = (webhook_type == "contract_wallet.updated") ? [:usec_timestamps] : []
      jobs = records.map do |record|
        payload = serializer.new(record, webhook: true, includes:).serialize
        SendWebhookJob.new(webhook_type, record, {payload: payload.to_json})
      end

      AfterCommitEverywhere.after_commit do
        jobs.one? ? jobs.first.enqueue : ApplicationJob.perform_all_later(jobs)
      end
    end

    def self.subscribed?(organization, webhook_type, webhook_subscription_cache: {})
      key = [organization.id, webhook_type]
      return webhook_subscription_cache[key] if webhook_subscription_cache.key?(key)

      webhook_subscription_cache[key] = organization.product_catalog_enabled? && organization.catalog_wallets_enabled? &&
        organization.webhook_endpoints.listening_to(webhook_type).exists?
    end
  end
end
