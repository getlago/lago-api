# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      # Turns the transient errors a tax provider call raises into the failure a request answers with.
      # The tax jobs retry on these errors instead, which a request cannot wait for.
      module ProviderFailures
        UNAVAILABLE_MESSAGE = "The tax provider is temporarily unavailable. Try again later."

        # The failed draft reaches the jobs as `validation: field: message; field: message`.
        FONOA_CUSTOMER_ADDRESS_REFUSED = /(?:\A(?:validation: )?|; )customer\.(?:country|tax_region|zip_code):/

        def self.errors
          [BaseService::ThrottlingError, *Integrations::Aggregator::BaseService.retryable_errors]
        end

        # True when the provider refused the customer's address. An address edit is the only change that deletes
        # a customer tax error, so any other refusal must stay false: the wallet refreshes would never restart.
        def self.customer_address_refused?(message)
          message = message.to_s

          message.include?(Integrations::Aggregator::Taxes::BaseService::CUSTOMER_ADDRESS_INVALID) ||
            message.match?(FONOA_CUSTOMER_ADDRESS_REFUSED)
        end

        # request_limit: :third_party answers a request limit as any other provider failure, for
        # callers that have no 429 mapping (GraphQL).
        def self.fail!(result:, error:, provider:, request_limit: :too_many_requests)
          if request_limit == :too_many_requests
            case error
            when BaseService::ThrottlingError
              return result.too_many_provider_requests_failure!(provider_name: error.provider_name, error:)
            when Integrations::Aggregator::RequestLimitError
              report(error, provider)
              return result.too_many_provider_requests_failure!(
                provider_name: provider,
                error: BaseService::ThrottlingError.new(provider_name: provider)
              )
            end
          end

          report(error, provider)
          result.third_party_failure!(third_party: provider, error_code: nil, error_message: UNAVAILABLE_MESSAGE)
        end

        # The raw message can hold the provider URL, its body and headers, so clients get a fixed one
        # and the raw error goes to Sentry.
        def self.report(error, provider)
          Sentry.capture_message(
            "Tax provider #{provider} failed on a request",
            level: :warning,
            extra: {provider:, error_class: error.class.name, error_message: error.message}
          )
        end
      end
    end
  end
end
