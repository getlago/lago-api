# frozen_string_literal: true

module CatalogWallets
  class SettleDueGrantsJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_BILLING"])
        :billing
      else
        :default
      end
    end

    unique :until_executing, on_conflict: :log

    retry_on BaseLockService::FailedToAcquireLock, BaseService::LockAcquisitionFailure,
      attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

    def perform(catalog_wallet_id)
      catalog_wallet = CatalogWallet.joins(:customer).where(customers: {deleted_at: nil}).find_by(id: catalog_wallet_id)

      if catalog_wallet && !catalog_wallet.organization.billing_paused?
        CatalogWallets::SettleDueGrantsService.call!(catalog_wallet:)
      end
    end
  end
end
