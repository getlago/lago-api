# frozen_string_literal: true

module Customers
  class GenerateCheckoutUrlService < BaseService
    Result = BaseResult

    def initialize(customer:, success_redirect_url: nil)
      @customer = customer
      @provider_customer = customer&.provider_customer
      @success_redirect_url = success_redirect_url

      super
    end

    def call
      return result.not_found_failure!(resource: "customer") if customer.blank?

      if provider_customer.blank?
        return result.single_validation_failure!(
          error_code: "no_linked_payment_provider"
        )
      end

      url_result = ::PaymentProviders::ValidateSuccessRedirectUrlService.call(success_redirect_url:, provider_customer:)
      return result.fail_with_error!(url_result.error) if url_result.failure?

      # Only the Stripe service takes a success URL, and the check above refuses one for the others.
      options = {send_webhook: false, success_redirect_url:}.compact
      PaymentProviderCustomers::Factory.for(provider_customer)
        .call(:generate_checkout_url, provider_customer, **options)
    # The provider services raise these for the checkout URL jobs, which retry on them. A request
    # answers them at once.
    rescue ::Adyen::AdyenError => e
      result.third_party_failure!(third_party: "Adyen", error_code: e.code, error_message: e.msg)
    rescue ::GoCardlessPro::Error => e
      result.third_party_failure!(third_party: "GoCardless", error_code: e.code, error_message: e.message)
    rescue ::Stripe::StripeError => e
      result.third_party_failure!(third_party: "Stripe", error_code: e.code, error_message: e.message)
    end

    private

    attr_reader :customer, :provider_customer, :success_redirect_url
  end
end
