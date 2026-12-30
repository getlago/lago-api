# frozen_string_literal: true

module Types
  module Integrations
    module Nango
      class CreateReconnectSessionInput < Types::BaseInputObject
        graphql_name "CreateNangoReconnectSessionInput"

        argument :id, ID, required: true, description: "The integration whose Nango connection is re-authorized"
      end
    end
  end
end
