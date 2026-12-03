# frozen_string_literal: true

module Integrations
  module Aggregator
    module Payments
      class CreateJob < ApplicationJob
        include ConcurrencyThrottlable

        queue_as "integrations"

        unique :until_executed, on_conflict: :log

        retry_on LagoHttpClient::HttpError, wait: :polynomially_longer, attempts: 5
        retry_on Integrations::Aggregator::BasePayload::Failure, wait: :polynomially_longer, attempts: 10
        retry_on RequestLimitError, wait: :polynomially_longer, attempts: 100
        retry_on BaseService::ThrottlingError, wait: :polynomially_longer, attempts: 25
        # NOTE: A QuickBooks timeout retry waits longer than Nango's 5-minute action timeout, so the payment the
        # timed out call may still create is found by its Lago note instead of being created again.
        QUICKBOOKS_READ_TIMEOUT_DELAY = 6.minutes

        # NOTE: `executions_for` and `determine_delay` are the ActiveJob internals `retry_on` uses, as in
        # `Invoices::CreateJob`. Other providers keep 25 attempts with polynomial backoff.
        rescue_from(Net::ReadTimeout) do |error|
          executions_count = executions_for([Net::ReadTimeout])

          if executions_count >= 25
            instrument :retry_stopped, error:
            raise
          end

          wait_strategy = quickbooks? ? QUICKBOOKS_READ_TIMEOUT_DELAY : :polynomially_longer

          retry_job(
            wait: determine_delay(seconds_or_duration_or_algorithm: wait_strategy, executions: executions_count),
            error:
          )
        end

        def perform(payment:)
          result = Integrations::Aggregator::Payments::CreateService.call(payment:)
          result.raise_if_error!
        end

        private

        def quickbooks?
          payment = arguments.first[:payment]
          payment&.customer&.integration_customers&.accounting_kind&.first&.integration&.provider_key == "quickbooks"
        end
      end
    end
  end
end
