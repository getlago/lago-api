# frozen_string_literal: true

module Mutations
  module PaymentProviders
    module CheckoutCom
      class Update < Base
        REQUIRED_PERMISSION = "organization:integrations:update"

        graphql_name "UpdateCheckoutComPaymentProvider"
        description "Update Checkout.com payment provider"

        input_object_class Types::PaymentProviders::UpdateInput

        type Types::PaymentProviders::CheckoutCom
      end
    end
  end
end
