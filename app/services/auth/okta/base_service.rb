# frozen_string_literal: true

module Auth
  module Okta
    class BaseService < BaseService
      include Auth::SsoIntegrationChecks
      include Auth::SsoProviderRequests

      private

      # Set by `query_okta_access_token`. Kept off `result`, as it is a secret and holds personal data.
      attr_reader :sso_id_token

      def check_code
        raise ValidationError, "code_not_found" if code.blank?
      end

      def check_state
        raise ValidationError, "state_not_found" unless valid_state_format?

        result.email = consume_sso_state(state) || raise(ValidationError, "state_not_found")
        raise ValidationError, "invalid_state_secret" unless sso_state_secret_matches?(state_secret)
      end

      def check_okta_integration(email)
        email_domain = email.split("@").last
        okta_integration = ::Integrations::OktaIntegration
          .where("settings->>'domain' IS NOT NULL")
          .where("settings->>'domain' = ?", email_domain)
          .first

        raise ValidationError, "domain_not_configured" if okta_integration.blank?
        raise ValidationError, "state_not_found" unless sso_state_issued_for?(okta_integration)

        result.okta_integration = okta_integration
      end

      def sso_integration
        result.okta_integration
      end

      def sso_login_method
        Organizations::AuthenticationMethods::OKTA
      end

      def check_invite(email)
        invite = Invite.pending.find_by(token: invite_token)

        raise ValidationError, "invite_not_found" if invite.blank?
        raise ValidationError, "invite_email_mismatch" if invite.email != email

        result.invite = invite
      end

      def query_okta_access_token
        params = {
          client_id: result.okta_integration.client_id,
          client_secret: result.okta_integration.client_secret,
          grant_type: "authorization_code",
          code:,
          redirect_uri: "#{Rails.application.config.lago_front_url}/auth/okta/callback"
        }

        params[:code_verifier] = sso_code_verifier if sso_code_verifier

        token_client = LagoHttpClient::Client.new(
          "https://#{result.okta_integration.host}/oauth2/v1/token",
          max_response_bytes: MAX_RESPONSE_BYTES,
          block_private_addresses: true
        )
        response = sso_provider_request("token") { token_client.post_url_encoded(params, {}) } ||
          raise(ValidationError, "okta_request_error")
        @sso_id_token = response["id_token"]
        result.okta_access_token = response["access_token"]
      end

      # NOTE: Okta casing is not guaranteed to match the typed email.
      def check_userinfo(email)
        userinfo_client = LagoHttpClient::Client.new(
          "https://#{result.okta_integration.host}/oauth2/v1/userinfo",
          max_response_bytes: MAX_RESPONSE_BYTES,
          block_private_addresses: true
        )
        userinfo_headers = {"Authorization" => "Bearer #{result.okta_access_token}"}
        response = sso_provider_request("userinfo") { userinfo_client.get(headers: userinfo_headers) } ||
          raise(ValidationError, "okta_request_error")

        raise ValidationError, "okta_userinfo_error" unless response["email"]&.casecmp?(email)

        result.userinfo = response
      end

      # The check only observes: it logs its outcome, and the callback continues whatever its result.
      def check_id_token
        CheckIdTokenService.call(
          integration: result.okta_integration,
          id_token: sso_id_token,
          nonce: sso_nonce,
          userinfo: result.userinfo
        )
      end
    end

    class ValidationError < StandardError; end
  end
end
