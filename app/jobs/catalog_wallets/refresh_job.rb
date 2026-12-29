# frozen_string_literal: true

module CatalogWallets
  class RefreshJob < ApplicationJob
    RETRIED_ERRORS = [ActiveRecord::LockWaitTimeout, *Integrations::Aggregator::BaseService.retryable_errors].freeze

    queue_as do
      contract = arguments.first
      Utils::DedicatedWorkerConfig.queue_for(
        contract&.organization_id,
        dedicated: Utils::DedicatedWorkerConfig::DEDICATED_WALLETS_QUEUE,
        default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_WALLETS"]) ? :wallets : :low_priority
      )
    end

    unique :until_executed, on_conflict: :log, lock_ttl: 2.hours

    retry_on(*RETRIED_ERRORS, wait: :polynomially_longer, attempts: 6) do |job, error|
      # Release the uniqueness lock before flagging: the flag writes the contract row, which can time out as well.
      job.lock_strategy.unlock(resource: job.lock_key)
      job.arguments.first.update_awaiting_wallet_refresh!(true)
      raise error
    end

    retry_on(
      BaseService::ThrottlingError,
      wait: linear_delay(5, max_seconds: 30),
      attempts: 10
    ) do |job, error|
      # Giving up is not a failure: the provider rate limit is shared and the clock job will
      # pick the contract up again, as the failed refresh flagged it.
      contract = job.arguments.first
      Rails.logger.warn({
        message: "CatalogWallets::RefreshJob reached max throttling retry attempts",
        job: job.class.name,
        organization_id: contract&.organization_id,
        contract_id: contract&.id,
        provider: error.provider_name.to_s,
        executions: job.executions
      }.to_json)

      # Swallowing the error skips the `after_perform` callback that releases the uniqueness lock,
      # so every re-enqueue from the clock would be dropped on conflict until `lock_ttl`.
      job.lock_strategy.unlock(resource: job.lock_key)
    end

    retry_on BaseLockService::FailedToAcquireLock, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay

    # Only a ledger move passes wallet_ids, as v1's balance increase does: a lock key apart from the contract's
    # refresh, run even once the flag is cleared. The refresh still covers every wallet of the contract.
    def perform(contract, wallet_ids: nil)
      # A retry runs whatever the flag: the failed refresh sets it back, unless that write timed out too.
      return if executions == 1 && wallet_ids.nil? && !contract.awaiting_wallet_refresh?
      # A refresh starts top-ups, alerts and webhooks: it waits for the reactivation, when the clock picks up the flag.
      return contract.update_awaiting_wallet_refresh!(true) if contract.organization.billing_paused?
      return if contract.customer.error_details.tax_error.exists?

      address = contract.customer.slice(*Customer::ADDRESS_FIELDS)
      CatalogWallets::OngoingBalance::RefreshService.call!(contract:)
    rescue BaseService::ThirdPartyFailure => e
      raise unless e.error_message.to_s.include?(Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID)

      create_tax_error(contract, e, address)
    end

    private

    def create_tax_error(contract, error, address)
      customer = contract.customer

      # An address edit deletes the tax errors, so a refusal of the address it replaced would never be deleted.
      customer.with_lock("FOR NO KEY UPDATE") do
        next if customer.slice(*Customer::ADDRESS_FIELDS) != address

        ErrorDetails::CreateService.call!(
          owner: customer,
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
end
