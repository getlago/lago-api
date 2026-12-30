# frozen_string_literal: true

module PaymentProviders
  class StripeProvider < BaseProvider
    AMOUNT_TOO_SMALL_ERROR_CODE = "amount_too_small"
    NEED_3DS_ERROR_CODE = "authentication_required"

    StripePayment = Data.define(:id, :status, :metadata, :error_code)

    SUCCESS_REDIRECT_URL = "https://stripe.com/"

    TEST_KEY_PREFIXES = %w[sk_test_ rk_test_].freeze

    # NOTE: find the complete list of event types at https://stripe.com/docs/api/events/types
    WEBHOOKS_EVENTS = %w[
      setup_intent.succeeded
      payment_intent.payment_failed
      payment_intent.succeeded
      payment_intent.canceled
      payment_method.detached
      charge.refund.updated
      customer.updated
      charge.dispute.closed
      customer_cash_balance_transaction.created
    ].freeze

    # NOTE: sent only to a connection that invoices in Stripe, so other accounts get no invoice events.
    INVOICE_WEBHOOKS_EVENTS = %w[
      invoice.paid
      invoice.payment_failed
    ].freeze

    PROCESSING_STATUSES = %w[
      processing
      requires_capture
      requires_action
      requires_confirmation
    ].freeze
    SUCCESS_STATUSES = %w[succeeded].freeze
    FAILED_STATUSES = %w[canceled requires_payment_method].freeze
    REFUSAL_STATUSES = %w[requires_payment_method].freeze
    SUPPORTED_EU_BANK_TRANSFER_COUNTRIES = %w[BE DE ES FR IE NL].freeze

    # NOTE: Lago stores these currencies with subunit_to_unit 1, but Stripe reads their amounts in hundredths.
    TWO_DECIMAL_OVERRIDE_CURRENCIES = %w[HUF ISK UGX].freeze

    # NOTE: retrying one of these can change the answer, so jobs talking to stripe retry them and
    #       lookups let them propagate rather than acting on data they could not confirm.
    TRANSIENT_ERRORS = [
      ::Stripe::APIConnectionError,
      ::Stripe::APIError,
      ::Stripe::RateLimitError
    ].freeze

    # NOTE: retrying one of these never changes the answer, so a lookup that hits one falls back
    #       to whatever it already has rather than failing the job.
    PERMANENT_ERRORS = [
      ::Stripe::AuthenticationError,
      ::Stripe::InvalidRequestError,
      ::Stripe::PermissionError
    ].freeze

    settings_accessors :webhook_id
    secrets_accessors :secret_key
    settings_accessors :supports_3ds
    settings_accessors :require_terms_of_service_consent, default: false
    settings_accessors :seller_profile
    settings_accessors :invoice_in_stripe, default: false

    validates :secret_key, presence: true
    validates :success_redirect_url, url: true, allow_nil: true, length: {maximum: 1024}

    def self.to_stripe_amount(amount_cents, currency)
      if two_decimal_override_currency?(currency)
        amount_cents * 100
      else
        amount_cents
      end
    end

    def self.from_stripe_amount(amount, currency)
      if amount.nil?
        nil
      elsif two_decimal_override_currency?(currency)
        amount / 100
      else
        amount
      end
    end

    def self.two_decimal_override_currency?(currency)
      TWO_DECIMAL_OVERRIDE_CURRENCIES.include?(currency.to_s.upcase)
    end
    private_class_method :two_decimal_override_currency?

    # Only a test secret or restricted key proves test mode: any other key is treated as live.
    def test_mode_credentials?
      secret_key.to_s.start_with?(*TEST_KEY_PREFIXES)
    end

    def payment_type
      "stripe"
    end

    def webhook_events
      invoice_in_stripe ? WEBHOOKS_EVENTS + INVOICE_WEBHOOKS_EVENTS : WEBHOOKS_EVENTS
    end

    # The integration row that holds this connection's Stripe product mappings.
    def invoicing_integration
      organization.stripe_invoicing_integrations.for_payment_provider(self).first
    end

    def retriable_authentication_failure?(error_code, payment:)
      return false unless error_code == NEED_3DS_ERROR_CODE

      supports_3ds.present? || payment.gated_subscription_activation?
    end
  end
end

# == Schema Information
#
# Table name: payment_providers
# Database name: primary
#
#  id              :uuid             not null, primary key
#  code            :string           not null
#  deleted_at      :datetime
#  name            :string           not null
#  secrets         :string
#  settings        :jsonb            not null
#  type            :string           not null
#  created_at      :datetime         not null
#  updated_at      :datetime         not null
#  organization_id :uuid             not null
#
# Indexes
#
#  index_payment_providers_on_code_and_organization_id  (code,organization_id) UNIQUE WHERE (deleted_at IS NULL)
#  index_payment_providers_on_organization_id           (organization_id)
#
# Foreign Keys
#
#  fk_rails_...  (organization_id => organizations.id)
#
