# frozen_string_literal: true

module Mutations
  module PaymentProviders
    module CheckoutCom
      class Create < Base
        REQUIRED_PERMISSION = "organization:integrations:create"

        graphql_name "AddCheckoutComPaymentProvider"
        description "Add or update Checkout.com payment provider"

        input_object_class Types::PaymentProviders::CheckoutComInput

        type Types::PaymentProviders::CheckoutCom
      end
    end
  end
end
