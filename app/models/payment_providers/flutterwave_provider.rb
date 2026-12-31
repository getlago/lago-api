# frozen_string_literal: true

module PaymentProviders
  class FlutterwaveProvider < BaseProvider
    FlutterwavePayment = Data.define(:id, :status, :metadata)

    SUCCESS_REDIRECT_URL = "https://www.flutterwave.com/ng"
    API_URL = "https://api.flutterwave.com/v3"
    TEST_SECRET_KEY_PREFIX = "FLWSECK_TEST"

    PROCESSING_STATUSES = %w[pending].freeze
    SUCCESS_STATUSES = %w[successful].freeze
    FAILED_STATUSES = %w[failed cancelled].freeze
    REFUSAL_STATUSES = %w[failed].freeze

    # NOTE: Flutterwave does not resend a webhook it got a 200 for, so jobs retry these
    #       rather than dropping a payment that went through.
    TRANSIENT_ERRORS = [
      LagoHttpClient::HttpError,
      *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES,
      *LagoHttpClient::Client::CONNECT_FALLBACK_ERRORS,
      Errno::ECONNABORTED,
      Errno::EPIPE,
      Net::HTTPBadResponse
    ].uniq.freeze

    # NOTE: a 4xx will fail the same way on every retry.
    def self.transient_error?(error)
      return false unless TRANSIENT_ERRORS.any? { |klass| error.is_a?(klass) }
      return true unless error.is_a?(LagoHttpClient::HttpError)

      code = error.error_code.to_i
      code == 429 || code >= 500
    end

    secrets_accessors :secret_key, :webhook_secret

    validates :secret_key, presence: true
    validates :success_redirect_url, url: true, allow_nil: true, length: {maximum: 1024}

    before_create :generate_webhook_secret

    def payment_type
      "flutterwave"
    end

    def api_url
      API_URL
    end

    # Flutterwave serves both modes on one host and tells them apart by the secret key.
    def test_mode_credentials?
      secret_key.to_s.start_with?(TEST_SECRET_KEY_PREFIX)
    end

    private

    def generate_webhook_secret
      self.webhook_secret = SecureRandom.hex(32) if webhook_secret.blank?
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
