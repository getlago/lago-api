# frozen_string_literal: true

require "redis"

module Auth
  module Okta
    class AuthorizeService < BaseService
      Result = BaseResult[:okta_integration, :invite, :url]

      def initialize(email:, invite_token: nil)
        @email = email
        @invite_token = invite_token

        super
      end

      def call
        check_invite(email) if invite_token.present?
        check_okta_integration(email)
        flow_params = issue_sso_state(state, email:)

        params = {
          client_id: result.okta_integration.client_id,
          response_type: "code",
          response_mode: "query",
          scope: "openid profile email",
          redirect_uri: "#{Rails.application.config.lago_front_url}/auth/okta/callback",
          state:,
          **flow_params
        }
        result.url = URI::HTTPS.build(
          host: result.okta_integration.host,
          path: "/oauth2/v1/authorize",
          query: params.to_query
        ).to_s

        result
      rescue ValidationError => e
        result.single_validation_failure!(error_code: e.message)
        result
      end

      private

      attr_reader :email, :invite_token

      def state
        @state ||= SecureRandom.uuid
      end
    end
  end
end
