# frozen_string_literal: true

module PaymentProviders
  module CheckoutCom
    # Thin wrapper over the Checkout.com REST API for one connected provider.
    # Raises LagoHttpClient::HttpError on a non-success response.
    class ApiClient
      def initialize(payment_provider)
        @payment_provider = payment_provider
      end

      def post(path, body, idempotency_key: nil)
        headers = auth_headers
        headers["Cko-Idempotency-Key"] = idempotency_key if idempotency_key.present?

        response = LagoHttpClient::Client.new("#{payment_provider.base_url}#{path}")
          .post_with_response(body.compact, headers)
        JSON.parse(response.body.presence || "{}")
      end

      def get(path)
        LagoHttpClient::Client.new("#{payment_provider.base_url}#{path}").get(headers: auth_headers)
      end

      private

      attr_reader :payment_provider

      def auth_headers
        {
          "Authorization" => "Bearer #{payment_provider.secret_key}",
          "Content-Type" => "application/json"
        }
      end
    end
  end
end
