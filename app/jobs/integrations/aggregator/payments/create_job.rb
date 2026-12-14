# frozen_string_literal: true

module Integrations
  module Aggregator
    module Payments
      class CreateJob < ApplicationJob
        include ConcurrencyThrottlable

        queue_as "integrations"

        unique :until_executed, on_conflict: :log

        retry_on Integrations::Aggregator::BasePayload::Failure, wait: :polynomially_longer, attempts: 10
        retry_on RequestLimitError, wait: :polynomially_longer, attempts: 100
        retry_on BaseService::ThrottlingError, wait: :polynomially_longer, attempts: 25

        # NOTE: A QuickBooks retry after a call that may have reached Nango waits longer than Nango's 5-minute
        # action timeout, so the payment that call may still create is found by its Lago note instead of being
        # created again. Other providers keep their polynomial backoff.
        QUICKBOOKS_RETRY_DELAY = 6.minutes

        rescue_from(LagoHttpClient::HttpError) { |error| retry_after_provider_call(error, attempts: 5) }
        rescue_from(Net::ReadTimeout) { |error| retry_after_provider_call(error, attempts: 25) }

        def perform(payment:)
          result = Integrations::Aggregator::Payments::CreateService.call(payment:)
          result.raise_if_error!
        end

        private

        # NOTE: `executions_for` and `determine_delay` are the ActiveJob internals `retry_on` uses, as in
        # `Invoices::CreateJob`.
        def retry_after_provider_call(error, attempts:)
          executions_count = executions_for([error.class])

          if executions_count >= attempts
            instrument(:retry_stopped, error:)
            raise error
          end

          wait_strategy = quickbooks? ? QUICKBOOKS_RETRY_DELAY : :polynomially_longer

          retry_job(
            wait: determine_delay(seconds_or_duration_or_algorithm: wait_strategy, executions: executions_count),
            error:
          )
        end

        def quickbooks?
          payment = arguments.first[:payment]
          payment&.customer&.integration_customers&.accounting_kind&.first&.integration&.provider_key == "quickbooks"
        end
      end
    end
  end
end
