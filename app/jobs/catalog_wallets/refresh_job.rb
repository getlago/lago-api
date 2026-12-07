# frozen_string_literal: true

module CatalogWallets
  class RefreshJob < ApplicationJob
    queue_as do
      contract = arguments.first
      Utils::DedicatedWorkerConfig.queue_for(
        contract&.organization_id,
        dedicated: Utils::DedicatedWorkerConfig::DEDICATED_WALLETS_QUEUE,
        default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WALLETS"]) ? :wallets : :low_priority
      )
    end

    unique :until_executed, on_conflict: :log, lock_ttl: 2.hours

    retry_on(
      BaseService::TooManyProviderRequestsFailure,
      wait: linear_delay(5, max_seconds: 30),
      attempts: 10
    ) do |job, error|
      # Giving up is not a failure: the provider rate limit is shared and the clock job will
      # pick the contract up again, as the flag was set again.
      Rails.logger.warn(
        "CatalogWallets::RefreshJob reached max throttling retry attempts " \
        "contract_id=#{job.arguments.first&.id} provider=#{error.provider_name}"
      )

      # Swallowing the error skips the `after_perform` callback that releases the uniqueness lock,
      # so every re-enqueue from the clock would be dropped on conflict until `lock_ttl`.
      job.lock_strategy.unlock(resource: job.lock_key)
    end

    retry_on(*Integrations::Aggregator::BaseService.retryable_errors, wait: :polynomially_longer, attempts: 6)
    retry_on BaseLockService::FailedToAcquireLock, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

    def perform(contract)
      return unless contract.awaiting_wallet_refresh?
      return if contract.customer.error_details.tax_error.exists?

      # Cleared before the usage is read, so a change landing during the run flags the contract again.
      contract.update_awaiting_wallet_refresh!(false)
      cleared = true
      CatalogWallets::OngoingBalance::RefreshService.call!(contract:, raise_transient_provider_errors: true)
      refreshed = true
    rescue BaseService::ThirdPartyFailure => e
      raise unless e.error_message.to_s.include?(Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID)

      create_tax_error(contract, e)
    ensure
      # Any incomplete run, a Sidekiq shutdown included, flags the contract again for the clock or the retry.
      # After an address refusal it lets the clock refresh the contract once an address change deletes the tax error.
      contract.update_awaiting_wallet_refresh!(true) if cleared && !refreshed
    end

    private

    def create_tax_error(contract, error)
      ErrorDetails::CreateService.call!(
        owner: contract.customer,
        organization: contract.organization,
        params: {
          error_code: :tax_error,
          details: {
            tax_error: error.error_message,
            backtrace: error.backtrace,
            error: error.inspect.to_json
          }.compact
        }
      )
    end
  end
end
