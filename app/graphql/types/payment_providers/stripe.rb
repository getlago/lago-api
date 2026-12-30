# frozen_string_literal: true

module Types
  module PaymentProviders
    class Stripe < Types::BaseObject
      graphql_name "StripeProvider"

      field :code, String, null: false
      field :id, ID, null: false
      field :name, String, null: false

      field :invoice_in_stripe, Boolean, null: false
      field :invoicing_integration_id, ID, null: true
      field :require_terms_of_service_consent, Boolean, null: true
      field :secret_key, ObfuscatedStringType, null: true, permission: "organization:integrations:view"
      field :seller_profile, String, null: true, permission: "organization:integrations:view"
      field :success_redirect_url, String, null: true, permission: "organization:integrations:view"
      field :supports_3ds, Boolean, null: true

      def invoicing_integration_id
        object.invoicing_integration&.id
      end
    end
  end
end
