# frozen_string_literal: true

module PaymentProviders
  class CheckoutComProvider < BaseProvider
    CheckoutComPayment = Data.define(:id, :status, :metadata, :source_id, :provider_customer_id, :card_details) do
      def initialize(id:, status:, metadata: {}, source_id: nil, provider_customer_id: nil, card_details: {})
        super
      end
    end

    SUCCESS_REDIRECT_URL = "https://www.checkout.com/"
    TEST_SECRET_KEY_PREFIX = "sk_sbox_"

    # Checkout.com payment statuses. A payment requested with capture is only
    # settled once it reaches Captured; Authorized is still in flight.
    PROCESSING_STATUSES = %w[Pending Authorized].freeze
    SUCCESS_STATUSES = %w[Captured].freeze
    FAILED_STATUSES = %w[Declined Voided Expired Canceled].freeze

    # Lago (Money) and Checkout.com agree on minor units for every currency
    # except CLP: Lago stores whole pesos, Checkout.com expects hundredths.
    # https://www.checkout.com/docs/payments/accept-payments/format-the-amount-value
    HUNDREDTHS_CURRENCIES = %w[CLP].freeze

    secrets_accessors :secret_key, :webhook_secret
    settings_accessors :api_prefix, :processing_channel_id

    validates :secret_key, presence: true
    validates :webhook_secret, presence: true
    # The merchant-specific subdomain prefix: the first eight characters of the
    # client_id, without the cli_ prefix. Every API call must use it.
    validates :api_prefix, presence: true, format: {with: /\A[a-z0-9]{8}\z/i}
    validates :processing_channel_id, format: {with: /\Apc_\w+\z/}, allow_nil: true
    validates :success_redirect_url, url: true, allow_nil: true, length: {maximum: 1024}

    def self.to_checkout_com_amount(amount_cents, currency)
      return amount_cents if amount_cents.nil?

      hundredths_currency?(currency) ? amount_cents * 100 : amount_cents
    end

    def self.from_checkout_com_amount(amount, currency)
      return amount if amount.nil?

      hundredths_currency?(currency) ? amount / 100 : amount
    end

    def self.hundredths_currency?(currency)
      HUNDREDTHS_CURRENCIES.include?(currency.to_s.upcase)
    end
    private_class_method :hundredths_currency?

    def payment_type
      "checkout_com"
    end

    # Sandbox and production are told apart by the secret key, and each
    # environment has its own api_prefix, so the host follows the key.
    def test_mode_credentials?
      secret_key.to_s.start_with?(TEST_SECRET_KEY_PREFIX)
    end

    def base_url
      host = test_mode_credentials? ? "api.sandbox.checkout.com" : "api.checkout.com"
      "https://#{api_prefix}.#{host}"
    end

    def webhook_endpoint
      URI.join(
        ENV["LAGO_API_URL"],
        "webhooks/checkout_com/#{organization_id}?code=#{URI.encode_www_form_component(code)}"
      )
    end
  end
end
