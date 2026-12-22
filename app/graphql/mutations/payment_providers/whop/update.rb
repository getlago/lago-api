# frozen_string_literal: true

module Mutations
  module PaymentProviders
    module Whop
      class Update < Base
        REQUIRED_PERMISSION = "organization:integrations:update"

        graphql_name "UpdateWhopPaymentProvider"
        description "Update Whop payment provider"

        input_object_class Types::PaymentProviders::WhopUpdateInput

        type Types::PaymentProviders::Whop
      end
    end
  end
end
