# frozen_string_literal: true

module V2
  class PaymentMethodSerializer < ModelSerializer
    timestamps :created_at, :updated_at, :deleted_at

    PRELOADS = %i[customer payment_provider].freeze
    DETAILS_KEYS = %i[type brand last4 expiration_month expiration_year].freeze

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

    # Renders only the stored keys of an allow-list: a payment method that is not a card has no card keys,
    # and internal or personal values of the column stay out. Providers store the expiry differently
    # (Stripe: 2 and 2027, Moneyhash: "02" and "26"), so it renders as "MM" and "YYYY" whatever the provider.
    def details
      stored = model.details || {}

      DETAILS_KEYS.each_with_object({}) do |key, details|
        value = stored[key.to_s]&.to_s
        next if value.nil?

        details[key] = case key
        when :expiration_month then expiration_month(value)
        when :expiration_year then expiration_year(value)
        else value
        end
      end
    end

    def expiration_month(value)
      value.match?(/\A\d\z/) ? value.rjust(2, "0") : value
    end

    def expiration_year(value)
      value.match?(/\A\d{2}\z/) ? "20#{value}" : value
    end
  end
end
