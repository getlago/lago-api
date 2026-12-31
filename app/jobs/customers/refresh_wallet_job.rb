# frozen_string_literal: true

module Customers
  class RefreshWalletJob < ApplicationJob
    RETRIED_ERRORS = [
      ActiveRecord::StaleObjectError,
      ActiveRecord::LockWaitTimeout,
      *Integrations::Aggregator::BaseService.retryable_errors
    ].freeze

    queue_as do
      customer = arguments.first
      Utils::DedicatedWorkerConfig.queue_for(
        customer&.organization_id,
        dedicated: Utils::DedicatedWorkerConfig::DEDICATED_WALLETS_QUEUE,
        default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WALLETS"]) ? :wallets : :low_priority
      )
    end

    unique :until_executed, on_conflict: :log, lock_ttl: 2.hours

    # One retry budget for every transient error: a mix of them shares the same 6 attempts.
    retry_on(*RETRIED_ERRORS, wait: :polynomially_longer, attempts: 6) do |job, error|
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
      # pick the customer up again, as the customer is flagged below (a top-up may not be).
      # Logged rather than raised to keep sustained throttling out of the dead set.
      # One JSON object per line, so log queries can filter on its keys.
      customer = job.arguments.first
      Rails.logger.warn({
        message: "RefreshWalletJob reached max throttling retry attempts",
        job: job.class.name,
        organization_id: customer&.organization_id,
        customer_id: customer&.id,
        provider: error.provider_name.to_s,
        executions: job.executions
      }.to_json)

      # The uniqueness lock is only released by the `after_perform` callback, which is skipped
      # when the job raises. Swallowing the error here also bypasses Sidekiq's death handler, so
      # the lock must be released explicitly: otherwise the customer stays locked for `lock_ttl`
      # and every re-enqueue from the clock job is silently dropped on conflict.
      job.lock_strategy.unlock(resource: job.lock_key)
      customer&.flag_wallets_for_refresh
    end

    def perform(customer, wallet_ids: nil)
      # wallet_ids marks an explicitly requested refresh (e.g. balance increase) that must run
      # even when the customer-wide awaiting_wallet_refresh flag is not set. The refresh itself
      # always covers every wallet: the cascade makes allocations interdependent.
      return if wallet_ids.nil? && !customer.awaiting_wallet_refresh?
      # A refresh starts top-ups, alerts and webhooks: it waits for the reactivation, when the clock picks up the flag.
      return customer.flag_wallets_for_refresh if customer.organization.billing_paused?
      return if customer.error_details.tax_error.exists?

      address = customer.slice(*Customer::ADDRESS_FIELDS)
      Customers::RefreshWalletsService.call!(customer:)
    rescue BaseService::ValidationFailure => e
      tax_error = Array(e.messages[:tax_error])

      raise unless tax_error.any? { |msg| Integrations::Aggregator::Taxes::ProviderFailures.customer_address_refused?(msg) }

      # An address edit deletes the tax errors, so a refusal of the address it replaced would never be deleted.
      customer.with_lock("FOR NO KEY UPDATE") do
        # The flag lets the clock job refresh a top-up that was not flagged with the new address.
        next customer.flag_wallets_for_refresh if customer.slice(*Customer::ADDRESS_FIELDS) != address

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
end
