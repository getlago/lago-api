# frozen_string_literal: true

module PaymentProviders
  module Whop
    class Client
      def initialize(payment_provider)
        @payment_provider = payment_provider
      end

      def create_webhook(body, idempotency_key:)
        post("webhooks", body, idempotency_key:)
      end

      def update_webhook(id, body)
        put("webhooks/#{id}", body)
      end

      def delete_webhook(id)
        delete("webhooks/#{id}")
      end

      private

      attr_reader :payment_provider

      def post(path, body, idempotency_key: nil)
        request_headers = headers
        request_headers["Idempotency-Key"] = idempotency_key if idempotency_key
        response = LagoHttpClient::Client.new(url(path)).post_with_response(body, request_headers)
        JSON.parse(response.body.presence || "{}")
      end

      def put(path, body)
        response = LagoHttpClient::Client.new(url(path)).put_with_response(body, headers)
        JSON.parse(response.body.presence || "{}")
      end

      def delete(path)
        LagoHttpClient::Client.new(url(path)).delete(headers:)
      end

      def url(path)
        "#{payment_provider.api_url}/#{path}"
      end

      def headers
        {
          "Authorization" => "Bearer #{payment_provider.api_key}",
          "Api-Version-Date" => PaymentProviders::WhopProvider::API_VERSION_DATE,
          "Content-Type" => "application/json",
          "Accept" => "application/json"
        }
      end
    end
  end
end
