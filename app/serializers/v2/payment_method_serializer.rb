# frozen_string_literal: true

module V2
  class PaymentMethodSerializer < ModelSerializer
    timestamps :created_at, :updated_at, :deleted_at

    PRELOADS = %i[customer payment_provider].freeze
    DETAILS_KEYS = %w[type brand last4 expiration_month expiration_year].freeze

    def serialize
      {
        lago_id: model.id,
        lago_customer_id: model.customer_id,
        external_customer_id: model.customer.external_id,
        is_default: model.is_default,
        payment_provider_code: model.payment_provider&.code,
        payment_provider_name: model.payment_provider&.name,
        payment_provider_type: model.payment_provider_type,
        provider_method_id: model.provider_method_id,
        details:
      }
    end

    private

    # Providers store expiry as integers (Stripe) or strings (Moneyhash): render every value as a string, as GraphQL does.
    def details
      stored = model.details || {}
      DETAILS_KEYS.index_with { stored[it]&.to_s }
    end
  end
end
