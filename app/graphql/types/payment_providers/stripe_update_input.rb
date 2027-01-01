# frozen_string_literal: true

module Types
  module PaymentProviders
    class StripeUpdateInput < Types::PaymentProviders::UpdateInput
      graphql_name "StripeUpdateInput"

      description "Stripe update input arguments"

      argument :invoice_in_stripe, Boolean, required: false
      argument :secret_key, String, required: false
    end
  end
end
