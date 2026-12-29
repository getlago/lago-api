# frozen_string_literal: true

module Types
  module Auth
    module EntraId
      class AuthorizeInput < BaseInputObject
        graphql_name "EntraIdAuthorizeInput"

        argument :email, String, required: true
        argument :invite_token, String, required: false
        argument :state_secret_hash,
          String,
          required: false,
          description: "SHA-256 of the state secret, as 64 lower-case hexadecimal characters"
      end
    end
  end
end
