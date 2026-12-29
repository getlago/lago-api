# frozen_string_literal: true

require "redis"

module Auth
  module EntraId
    class AuthorizeService < BaseService
      Result = BaseResult[:entra_id_integration, :invite, :url]

      def initialize(email:, invite_token: nil, state_secret_hash: nil)
        @email = email
        @invite_token = invite_token
        @state_secret_hash = state_secret_hash

        super
      end

      def call
        raise ValidationError, "invalid_state_secret_hash" unless valid_sso_state_secret_hash?(state_secret_hash)

        check_invite(email) if invite_token.present?
        check_entra_id_integration(email)
        flow_params = issue_sso_state(state, email:, state_secret_hash:)

        params = {
          client_id: result.entra_id_integration.client_id,
          response_type: "code",
          response_mode: "query",
          scope: "openid profile email",
          redirect_uri: "#{Rails.application.config.lago_front_url}/auth/entra/callback",
          state:,
          **flow_params
        }
        result.url = URI::HTTPS.build(
          host: result.entra_id_integration.host,
          path: "/#{result.entra_id_integration.tenant_id}/oauth2/v2.0/authorize",
          query: params.to_query
        ).to_s

        result
      rescue ValidationError => e
        result.single_validation_failure!(error_code: e.message)
        result
      end

      private

      attr_reader :email, :invite_token, :state_secret_hash

      def state
        @state ||= SecureRandom.uuid
      end
    end
  end
end
