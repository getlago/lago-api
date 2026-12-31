# frozen_string_literal: true

module Mutations
  module Auth
    module Okta
      class Login < BaseMutation
        graphql_name "OktaLogin"

        input_object_class Types::Auth::Okta::LoginInput

        type Types::Payloads::LoginUserType

        def resolve(code:, state:, state_secret: nil)
          result = ::Auth::Okta::LoginService.call(code:, state:, state_secret:)
          result.success? ? result : result_error(result)
        end
      end
    end
  end
end
