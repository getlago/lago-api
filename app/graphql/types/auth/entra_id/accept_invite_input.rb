# frozen_string_literal: true

module Types
  module Auth
    module EntraId
      class AcceptInviteInput < BaseInputObject
        graphql_name "AcceptInviteInput"

        description "Accept Invite with Entra ID Oauth input arguments"

        argument :code, String, required: true
        argument :invite_token, String, required: true
        argument :state, String, required: true
        argument :state_secret,
          String,
          required: false,
          description: "Secret whose SHA-256 was sent as stateSecretHash, at most 128 characters"
      end
    end
  end
end
