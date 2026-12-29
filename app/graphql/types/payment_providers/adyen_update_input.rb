# frozen_string_literal: true

module Types
  module PaymentProviders
    class AdyenUpdateInput < Types::PaymentProviders::UpdateInput
      graphql_name "AdyenUpdateInput"

      description "Adyen update input arguments"

      argument :api_key, String, required: false
      argument :hmac_key, String, required: false
      argument :live_prefix, String, required: false
      argument :merchant_account, String, required: false
    end
  end
end
