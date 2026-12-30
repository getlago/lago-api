# frozen_string_literal: true

module PaymentProviders
  # Checks the URL a request asks the provider to send the payer back to. The allow-list keeps an API
  # key from turning a payment page into a redirect to any site.
  class ValidateSuccessRedirectUrlService < BaseService
    Result = BaseResult

    # The limit of the success_redirect_url setting of the providers.
    MAX_LENGTH = 1024

    def initialize(success_redirect_url:, provider_customer:)
      @success_redirect_url = success_redirect_url
      @provider_customer = provider_customer

      super
    end

    def call
      return result if success_redirect_url.nil?
      return failure("url_is_invalid") unless success_redirect_url.is_a?(String)
      return failure("value_is_too_long", max_length: MAX_LENGTH) if success_redirect_url.length > MAX_LENGTH
      return failure("url_is_invalid") unless LagoApi::Application.http_url?(success_redirect_url)
      return failure("url_not_allowed") unless allowed_origin?

      # Stripe only, on both endpoints: Lago cannot close a replaced payment link at most other providers,
      # and only the Stripe service passes a success URL to its checkout session.
      return failure("not_supported_by_payment_provider") unless provider_customer.is_a?(PaymentProviderCustomers::StripeCustomer)

      result
    end

    private

    attr_reader :success_redirect_url, :provider_customer

    def allowed_origin?
      Rails.application.config.success_redirect_allowed_origins.include?(LagoApi::Application.origin_of(success_redirect_url))
    end

    def failure(error_code, **meta)
      result.single_validation_failure!(field: :success_redirect_url, error_code:, meta:)
    end
  end
end
