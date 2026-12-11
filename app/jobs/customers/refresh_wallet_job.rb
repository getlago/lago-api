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

    retry_on ActiveRecord::StaleObjectError, wait: :polynomially_longer, attempts: 6

    retry_on ActiveRecord::LockWaitTimeout, wait: :polynomially_longer, attempts: 6 do |job, error|
      # Release the uniqueness lock before flagging: the flag writes the customer row, which can time out as well.
      # The flag lets the clock job refresh a top-up that was not flagged, and the raise keeps the failure visible.
      job.lock_strategy.unlock(resource: job.lock_key)
      job.arguments.first.flag_wallets_for_refresh
      raise error
    end

    retry_on(
      BaseService::TooManyProviderRequestsFailure,
      wait: linear_delay(5, max_seconds: 30),
      attempts: 10
    ) do |job, error|
      # Giving up is not a failure: the provider rate limit is shared and the clock job will
      # pick the customer up again.
      # Logged rather than raised to keep sustained throttling out of the dead set.
      Rails.logger.warn(
        "RefreshWalletJob reached max throttling retry attempts" \
        "customer_id=#{job.arguments.first&.id} provider=#{error.provider_name}"
      )

      # The uniqueness lock is only released by the `after_perform` callback, which is skipped
      # when the job raises. Swallowing the error here also bypasses Sidekiq's death handler, so
      # the lock must be released explicitly: otherwise the customer stays locked for `lock_ttl`
      # and every re-enqueue from the clock job is silently dropped on conflict.
      job.lock_strategy.unlock(resource: job.lock_key)
    end

    retry_on(*Integrations::Aggregator::BaseService.retryable_errors, wait: :polynomially_longer, attempts: 6) do |job, error|
      # A top-up refresh can run for a customer that is not flagged: flag it so the next clock run
      # refreshes its wallets, then raise so the failure ends in the dead set and stays counted.
      job.arguments.first.flag_wallets_for_refresh
      raise error
    end

    def perform(customer, wallet_ids: nil)
      # wallet_ids marks an explicitly requested refresh (e.g. balance increase) that must run
      # even when the customer-wide awaiting_wallet_refresh flag is not set. The refresh itself
      # always covers every wallet: the cascade makes allocations interdependent.
      return if wallet_ids.nil? && !customer.awaiting_wallet_refresh?
      return if customer.error_details.tax_error.exists?

      Customers::RefreshWalletsService.call!(customer:)
    rescue BaseService::ValidationFailure => e
      tax_error = Array(e.messages[:tax_error])

      raise unless tax_error.any? { |msg| msg.include?(Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID) }

      ErrorDetails::CreateService.call!(
        owner: customer,
        organization: customer.organization,
        params: {
          error_code: :tax_error,
          details: {
            tax_error: e.messages[:tax_error]&.first,
            backtrace: e.backtrace,
            error: e.inspect.to_json
          }.compact
        }
      )
    end
  end
end
