# frozen_string_literal: true

module PaymentProviders
  class WhopProvider < BaseProvider
    API_URL = "https://api.whop.com/api/v1"
    SANDBOX_API_URL = "https://sandbox-api.whop.com/api/v1"
    API_VERSION_DATE = "2026-11-25"
    SUCCESS_REDIRECT_URL = "https://whop.com/"

    WEBHOOK_EVENTS = %w[
      payment.succeeded
      payment.failed
      payment.pending
      payment.canceled
      payment.requires_action
      setup_intent.succeeded
      refund.created
      refund.updated
      dispute.created
      dispute.updated
      dispute_alert.created
    ].freeze

    PROCESSING_STATUSES = %w[draft open pending authorized].freeze
    SUCCESS_STATUSES = %w[paid].freeze
    FAILED_STATUSES = %w[failed canceled blocked price_too_low uncollectible unresolved void requires_action].freeze
    REFUSAL_STATUSES = %w[failed blocked uncollectible requires_action].freeze

    # Whop leaves a declined payment `open` and says what happened in its substatus.
    FAILED_SUBSTATUSES = %w[failed canceled blocked price_too_low uncollectible unresolved].freeze

    secrets_accessors :api_key, :webhook_secret
    settings_accessors :account_id, :sandbox, :webhook_id

    # A key pasted next to the masked value is refused, not stored.
    validates :api_key, presence: true, format: {without: /•/, allow_blank: true}
    validates :account_id, presence: true, format: {with: /\Abiz_\w+\z/}
    validates :success_redirect_url, url: {https_only: true}, allow_nil: true, length: {maximum: 1024}

    # An off-session charge that asks the buyer for 3D Secure cannot complete without them: Lago fails it, like
    # Stripe's authentication-required decline, and dunning or a payment link takes over.
    def self.payment_status(whop_payment, event_type: nil)
      status = whop_payment["status"]
      return status if SUCCESS_STATUSES.include?(status)
      return whop_payment["substatus"] if FAILED_SUBSTATUSES.include?(whop_payment["substatus"])
      return "requires_action" if event_type == "payment.requires_action"

      status
    end

    def payment_type
      "whop"
    end

    def sandbox?
      ActiveModel::Type::Boolean.new.cast(sandbox) || false
    end

    def api_url
      sandbox? ? SANDBOX_API_URL : API_URL
    end

    # Whop keys look the same in both environments, which live on separate hosts: a key can only work against the
    # environment it was issued in, so the chosen host is what makes the connection test mode.
    def test_mode_credentials?
      sandbox?
    end

    def webhook_url
      URI.join(
        ENV["LAGO_API_URL"],
        "webhooks/whop/#{organization_id}?code=#{URI.encode_www_form_component(code)}"
      ).to_s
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
