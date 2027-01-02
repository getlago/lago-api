# frozen_string_literal: true

module Types
  module PaymentProviders
    class CheckoutCom < Types::BaseObject
      graphql_name "CheckoutComProvider"

      field :code, String, null: false
      field :id, ID, null: false
      field :name, String, null: false

      field :api_prefix, String, null: true, permission: "organization:integrations:view"
      field :processing_channel_id, String, null: true, permission: "organization:integrations:view"
      field :secret_key, ObfuscatedStringType, null: true, permission: "organization:integrations:view"
      field :success_redirect_url, String, null: true, permission: "organization:integrations:view"
      field :webhook_secret, ObfuscatedStringType, null: true, permission: "organization:integrations:view"
    end
  end
end
