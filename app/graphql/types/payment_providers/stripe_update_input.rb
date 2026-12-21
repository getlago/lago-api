# frozen_string_literal: true

module Types
  module PaymentProviders
    class StripeUpdateInput < Types::PaymentProviders::UpdateInput
      graphql_name "StripeUpdateInput"

      description "Stripe update input arguments"

      argument :secret_key, String, required: false
    end
  end
end
