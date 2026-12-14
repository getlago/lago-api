# frozen_string_literal: true

module Customers
  class RefreshWalletJob < ApplicationJob
    queue_as do
      customer = arguments.first
      Utils::DedicatedWorkerConfig.queue_for(
        customer&.organization_id,
        dedicated: Utils::DedicatedWorkerConfig::DEDICATED_WALLETS_QUEUE,
        default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WALLETS"]) ? :wallets : :low_priority
      )
    end

    unique :until_executed, on_conflict: :log, lock_ttl: 2.hours

    include WalletRefreshHandling

    def perform(customer, wallet_ids: nil)
      # wallet_ids marks an explicitly requested refresh (e.g. balance increase) that must run
      # even when the customer-wide awaiting_wallet_refresh flag is not set. The refresh itself
      # always covers every wallet: the cascade makes allocations interdependent.
      return if wallet_ids.nil? && !customer.awaiting_wallet_refresh?
      return if customer.error_details.tax_error.exists?

      Customers::RefreshWalletsService.call!(customer:)
    rescue BaseService::ValidationFailure => e
      record_tax_error(customer, e)
    end

    # The uniqueness lock is only released by the `after_perform` callback, which is skipped when the job
    # raises. Swallowing the error also bypasses Sidekiq's death handler, so the lock must be released
    # explicitly: otherwise the customer stays locked for `lock_ttl` and every re-enqueue from the clock
    # job is silently dropped on conflict.
    def give_up_on_throttling(error)
      super

      lock_strategy.unlock(resource: lock_key)
    end
  end
end
