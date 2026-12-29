# frozen_string_literal: true

module Mutations
  module Auth
    module EntraId
      class Authorize < BaseMutation
        graphql_name "EntraIdAuthorize"

        input_object_class Types::Auth::EntraId::AuthorizeInput

        type Types::Auth::EntraId::Authorize

        def resolve(email:, invite_token: nil, state_secret_hash: nil)
          result = ::Auth::EntraId::AuthorizeService.call(email:, invite_token:, state_secret_hash:)
          result.success? ? result : result_error(result)
        end
      end
    end
  end
end
