# frozen_string_literal: true

module PaymentProviders
  module Whop
    class Client
      def initialize(payment_provider)
        @payment_provider = payment_provider
      end

      # Whop states money as a decimal string in a `{amount, currency}` object on recent API versions, and as a bare
      # number on older ones.
      def self.amount_cents(money, currency)
        amount = money.is_a?(Hash) ? money["amount"] : money
        currency = money["currency"] if money.is_a?(Hash) && money["currency"].present?
        return if amount.nil? || currency.blank?

        Money.from_amount(BigDecimal(amount.to_s), currency.upcase).cents
      end

      def create_webhook(body, idempotency_key:)
        post("webhooks", body, idempotency_key:)
      end

      def delete_webhook(id)
        delete("webhooks/#{id}")
      end

      def create_checkout_configuration(body)
        post("checkout_configurations", body)
      end

      def delete_checkout_configuration(id)
        delete("checkout_configurations/#{id}")
      end

      def latest_payment_method(member_id:)
        get("payment_methods", params: {member_id:, first: 1, direction: "desc", expired: false, broken: false})["data"]&.first
      end

      def create_payment(body, idempotency_key:)
        post("payments", body, idempotency_key:)
      end

      def retrieve_payment(id)
        get("payments/#{id}")
      end

      def retrieve_payment_status(id)
        get("payments/#{id}/status")
      end

      def void_payment(id)
        post("payments/#{id}/void", {})
      end

      private

      attr_reader :payment_provider

      def post(path, body, idempotency_key: nil)
        request_headers = headers
        request_headers["Idempotency-Key"] = idempotency_key if idempotency_key
        response = LagoHttpClient::Client.new(url(path)).post_with_response(body, request_headers)
        JSON.parse(response.body.presence || "{}")
      end

      def get(path, params: nil)
        LagoHttpClient::Client.new(url(path)).get(headers:, params:)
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
