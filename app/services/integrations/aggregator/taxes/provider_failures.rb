# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      # Turns the transient errors a tax provider call raises into the failure a request answers with.
      # The tax jobs retry on these errors instead, which a request cannot wait for.
      module ProviderFailures
        UNAVAILABLE_MESSAGE = "The tax provider is temporarily unavailable. Try again later."

        def self.errors
          [BaseService::ThrottlingError, *Integrations::Aggregator::BaseService.retryable_errors]
        end

        # request_limit: :third_party answers a request limit as any other provider failure, for
        # callers that have no 429 mapping (GraphQL).
        def self.fail!(result:, error:, provider:, request_limit: :too_many_requests)
          if request_limit == :too_many_requests
            case error
            when BaseService::ThrottlingError
              return result.too_many_provider_requests_failure!(provider_name: error.provider_name, error:)
            when Integrations::Aggregator::RequestLimitError
              return result.too_many_provider_requests_failure!(provider_name: provider, error:)
            end
          end

          # The raw message can hold the class name or a full HTTP dump, so clients get a fixed one.
          Rails.logger.warn("Tax provider #{provider} failed: #{error.class}: #{error.message}")
          result.third_party_failure!(third_party: provider, error_code: nil, error_message: UNAVAILABLE_MESSAGE)
        end
      end
    end
  end
end
