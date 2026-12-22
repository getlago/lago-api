# frozen_string_literal: true

module PaymentProviders
  module Whop
    module Payments
      class CreateCheckoutLinkService < BaseService
        Result = BaseResult[:payment_url, :checkout_configuration_id]

        def initialize(payment_provider:, payable:, amount_cents:, title:)
          @payment_provider = payment_provider
          @payable = payable
          @amount_cents = amount_cents
          @title = title

          super
        end

        def call
          checkout_configuration = PaymentProviders::Whop::Client.new(payment_provider).create_checkout_configuration(
            account_id: payment_provider.account_id,
            mode: "payment",
            redirect_url: payment_provider.success_redirect_url.presence || PaymentProviders::WhopProvider::SUCCESS_REDIRECT_URL,
            variant: {
              currency: payable.currency.downcase,
              billing_type: "one_time",
              initial_price: Money.from_cents(amount_cents, payable.currency).to_f,
              override_tax_type: "inclusive",
              adaptive_pricing_enabled: false,
              title: title.truncate(100)
            },
            metadata: {
              lago_payable_id: payable.id,
              lago_payable_type: payable.class.name,
              lago_customer_id: payable.customer_id,
              lago_organization_id: payable.organization_id,
              lago_payment_provider_id: payment_provider.id
            }
          )

          result.payment_url = checkout_configuration["purchase_url"]
          result.checkout_configuration_id = checkout_configuration["id"]
          result
        end

        private

        attr_reader :payment_provider, :payable, :amount_cents, :title
      end
    end
  end
end
