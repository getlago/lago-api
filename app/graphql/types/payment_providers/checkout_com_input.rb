# frozen_string_literal: true

module Types
  module PaymentProviders
    class CheckoutComInput < BaseInputObject
      graphql_name "CheckoutComInput"

      description "Checkout.com input arguments"

      argument :api_prefix, String, required: true
      argument :code, String, required: true
      argument :name, String, required: true
      argument :processing_channel_id, String, required: false
      argument :secret_key, String, required: true
      argument :success_redirect_url, String, required: false
      argument :webhook_secret, String, required: true
    end
  end
end
