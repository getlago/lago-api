# frozen_string_literal: true

module Mutations
  module Auth
    module EntraId
      class Login < BaseMutation
        graphql_name "EntraIdLogin"

        input_object_class Types::Auth::EntraId::LoginInput

        type Types::Payloads::LoginUserType

        def resolve(code:, state:, state_secret: nil)
          result = ::Auth::EntraId::LoginService.call(code:, state:, state_secret:)
          result.success? ? result : result_error(result)
        end
      end
    end
  end
end
