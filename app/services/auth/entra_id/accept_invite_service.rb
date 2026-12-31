# frozen_string_literal: true

module Auth
  module EntraId
    class AcceptInviteService < BaseService
      Result = BaseResult[:email, :entra_id_integration, :invite, :entra_id_access_token, :userinfo]

      def initialize(invite_token:, code:, state:, state_secret: nil)
        @invite_token = invite_token
        @code = code
        @state = state
        @state_secret = state_secret

        super
      end

      def call
        check_state
        check_code
        check_entra_id_integration(result.email)
        check_invite(result.email)
        query_entra_id_access_token
        check_userinfo(result.email)
        check_id_token
        return login_method_not_authorized_failure unless integration_organization_allows_login_method?

        Invites::AcceptService.new.call(
          invite: result.invite,
          email: result.email,
          token: invite_token,
          password: SecureRandom.hex,
          login_method: Organizations::AuthenticationMethods::ENTRA_ID,
          token_claims: sso_token_claims
        )
      rescue ValidationError => e
        result.single_validation_failure!(error_code: e.message)
      end

      private

      attr_reader :invite_token, :code, :state, :state_secret
    end
  end
end
