# frozen_string_literal: true

module Customers
  class GenerateCheckoutUrlService < BaseService
    Result = BaseResult[:checkout_url, :payment_provider]

    def initialize(customer:, payment_provider_customer: nil)
      @customer = customer
      @payment_provider_customer = payment_provider_customer

      super
    end

    def call
      return result.not_found_failure!(resource: "customer") if customer.blank?

      if payment_provider_customer && payment_provider_customer.customer_id != customer.id
        return result.not_found_failure!(resource: "payment_provider_customer")
      end

      if provider_customer.blank?
        return result.single_validation_failure!(error_code: "no_linked_payment_provider")
      end

      url_result = PaymentProviderCustomers::Factory.for(provider_customer)
        .call(:generate_checkout_url, provider_customer, send_webhook: false)
      return result.fail_with_error!(url_result.error) unless url_result.success?

      result.checkout_url = url_result.checkout_url
      result.payment_provider = provider_customer.payment_provider if multi_connection?
      result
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

    attr_reader :customer, :payment_provider_customer

    def provider_customer
      @provider_customer ||=
        if multi_connection?
          connection = payment_provider_customer || customer.payment_connection
          connection unless connection&.manual?
        else
          customer.provider_customer
        end
    end

    def multi_connection?
      customer.organization.feature_flag_enabled?(:multi_connection)
    end
  end
end
