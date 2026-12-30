# frozen_string_literal: true

module Mutations
  module PaymentProviders
    module Whop
      class Create < Base
        REQUIRED_PERMISSION = "organization:integrations:create"

        graphql_name "AddWhopPaymentProvider"
        description "Add Whop payment provider"

        input_object_class Types::PaymentProviders::WhopInput

        type Types::PaymentProviders::Whop
      end
    end
  end
end
