# frozen_string_literal: true

module Types
  module PaymentProviders
    class Whop < Types::BaseObject
      graphql_name "WhopProvider"

      field :account_id, String, null: true, permission: "organization:integrations:view"
      field :api_key, ObfuscatedStringType, null: true, permission: "organization:integrations:view"
      field :code, String, null: false
      field :id, ID, null: false
      field :name, String, null: false
      field :sandbox, Boolean, null: false, method: :sandbox?
      field :success_redirect_url, String, null: true, permission: "organization:integrations:view"
    end
  end
end
