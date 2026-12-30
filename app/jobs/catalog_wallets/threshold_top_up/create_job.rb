# frozen_string_literal: true

module CatalogWallets
  module ThresholdTopUp
    class CreateJob < ApplicationJob
      queue_as do
        organization_id = if Utils::DedicatedWorkerConfig.any?
          CatalogWallet.with_discarded.where(id: arguments.first).pick(:organization_id)
        end

        Utils::DedicatedWorkerConfig.queue_for(
          organization_id,
          dedicated: Utils::DedicatedWorkerConfig::DEDICATED_WALLETS_QUEUE,
          default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WALLETS"]) ? :wallets : :low_priority
        )
      end

      unique :until_executing, on_conflict: :log

      retry_on BaseLockService::FailedToAcquireLock, BaseService::LockAcquisitionFailure, ActiveRecord::Deadlocked,
        attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay
      retry_on CatalogWallets::ThresholdTopUp::CreateService::RefreshPendingError, wait: :polynomially_longer, attempts: 10

      # Only the previous release passed a failed top-up's id, to recheck the wallet after the failure.
      # That recheck is gone: the wallet now waits for its next ongoing balance change.
      def perform(catalog_wallet_id, failed_transaction_id = nil)
        return if failed_transaction_id

        wallet = CatalogWallet.find_by(id: catalog_wallet_id)

        if wallet
          CatalogWallets::ThresholdTopUp::CreateService.call!(wallet:)
        end
      end
    end
  end
end
