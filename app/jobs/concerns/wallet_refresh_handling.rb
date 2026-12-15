# frozen_string_literal: true

# The retries and the tax-error handling of the jobs that refresh the wallets of a customer, so a retry
# added for one reaches the other.
module WalletRefreshHandling
  extend ActiveSupport::Concern

  included do
    retry_on ActiveRecord::StaleObjectError, wait: :polynomially_longer, attempts: 6

    retry_on(
      BaseService::TooManyProviderRequestsFailure,
      wait: linear_delay(5, max_seconds: 30),
      attempts: 10
    ) do |job, error|
      job.give_up_on_throttling(error)
      job.release_uniqueness_lock
    end

    retry_on(*Integrations::Aggregator::BaseService.retryable_errors, wait: :polynomially_longer, attempts: 6) do |job, error|
      # A top-up refresh can run for a customer that is not flagged: flag it so the next clock run
      # refreshes its wallets, then raise so the failure ends in the dead set and stays counted.
      job.arguments.first.flag_wallets_for_refresh
      raise error
    end
  end

  # Giving up is not a failure: the provider rate limit is shared and the clock job will pick the
  # customer up again. Logged rather than raised to keep sustained throttling out of the dead set.
  def give_up_on_throttling(error)
    Rails.logger.warn(
      "#{self.class.name.demodulize} reached max throttling retry attempts " \
      "customer_id=#{arguments.first&.id} provider=#{error.provider_name}"
    )
  end

  # Called when a retry gives up without raising: the lock is not released then, since the job's
  # after_perform is skipped. On a raising exit the gem's death handler unlocks the job's keys anyway.
  # Releasing the lock stays with the job that needs it (RefreshWalletJob overrides this): under
  # until_and_while_executing the enqueue lock was released when the run started, so an unlock here
  # could delete the lock of the run queued after it.
  def release_uniqueness_lock
  end

  private

  def record_tax_error(customer, error)
    tax_error = Array(error.messages[:tax_error])

    raise error unless tax_error.any? { |msg| msg.include?(Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID) }

    ErrorDetails::CreateService.call!(
      owner: customer,
      organization: customer.organization,
      params: {
        error_code: :tax_error,
        details: {
          tax_error: error.messages[:tax_error]&.first,
          backtrace: error.backtrace,
          error: error.inspect.to_json
        }.compact
      }
    )
  end
end
