# frozen_string_literal: true

module V1
  module PaymentProviders
    class CustomerCheckoutSerializer < ModelSerializer
      def serialize
        provider = options[:payment_provider]

        {
          lago_customer_id: model.id,
          external_customer_id: model.external_id,
          payment_provider: provider ? provider.payment_type : model.payment_provider,
          payment_provider_code: provider ? provider.code : model.payment_provider_code,
          checkout_url: options[:checkout_url]
        }
      end
    end
  end
end
