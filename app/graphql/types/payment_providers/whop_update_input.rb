# frozen_string_literal: true

module Types
  module PaymentProviders
    class WhopUpdateInput < Types::PaymentProviders::UpdateInput
      graphql_name "WhopUpdateInput"

      description "Whop update input arguments"

      argument :api_key, String, required: false
    end
  end
end
