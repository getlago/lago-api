# frozen_string_literal: true

module V2
  module Customers
    class CheckoutUrlSerializer < ModelSerializer
      CheckoutUrl = Data.define(:customer, :url, :payment_provider) do
        def initialize(customer:, url:, payment_provider: nil)
          super
        end
      end

      def serialize
        customer = model.customer
        provider = model.payment_provider

        {
          lago_customer_id: customer.id,
          external_customer_id: customer.external_id,
          payment_provider: provider ? provider.payment_type : customer.payment_provider,
          payment_provider_code: provider ? provider.code : customer.payment_provider_code,
          checkout_url: model.url
        }
      end
    end
  end
end
