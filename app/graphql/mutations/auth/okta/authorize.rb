# frozen_string_literal: true

module Mutations
  module Auth
    module Okta
      class Authorize < BaseMutation
        graphql_name "OktaAuthorize"

        input_object_class Types::Auth::Okta::AuthorizeInput

        type Types::Auth::Okta::Authorize

        def resolve(email:, invite_token: nil, state_secret_hash: nil)
          result = ::Auth::Okta::AuthorizeService.call(email:, invite_token:, state_secret_hash:)
          result.success? ? result : result_error(result)
        end
      end
    end
  end
end
