# frozen_string_literal: true

module Types
  module Auth
    module EntraId
      class LoginInput < BaseInputObject
        graphql_name "EntraIdLoginInput"

        argument :code, String, required: true
        argument :state, String, required: true
        argument :state_secret,
          String,
          required: false,
          description: "Secret whose SHA-256 was sent as stateSecretHash, at most 128 characters"
      end
    end
  end
end
