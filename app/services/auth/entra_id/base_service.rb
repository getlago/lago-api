# frozen_string_literal: true

module Auth
  module EntraId
    class BaseService < BaseService
      include Auth::SsoIntegrationChecks
      include Auth::SsoProviderRequests

      # Microsoft's OIDC userinfo endpoint. Azure AD exposes userinfo through
      # Microsoft Graph (not the tenant login host), so it is the same for every
      # commercial Entra tenant. Sovereign clouds (US Gov, China) use a different
      # Graph host and are out of scope for this integration.
      MICROSOFT_GRAPH_USERINFO_URL = "https://graph.microsoft.com/oidc/userinfo"

      private

      # Set by `query_entra_id_access_token`. Kept off `result`, as it is a secret and holds personal data.
      attr_reader :sso_id_token

      def check_code
        raise ValidationError, "code_not_found" if code.blank?
      end

      def check_state
        raise ValidationError, "state_not_found" unless valid_state_format?

        result.email = consume_sso_state(state) || raise(ValidationError, "state_not_found")
        raise ValidationError, "invalid_state_secret" unless sso_state_secret_matches?(state_secret)
      end

      def check_entra_id_integration(email)
        email_domain = email.split("@").last
        # NOTE: An exact match on the primary domain wins, as it did before domains were compared
        #       case-insensitively, so integrations whose domains differ only by casing keep
        #       their routing. The fallback order is fixed so the result is deterministic.
        entra_id_integration =
          ::Integrations::EntraIdIntegration.find_by("settings->>'domain' = ?", email_domain) ||
          ::Integrations::EntraIdIntegration.with_domain(email_domain).order(:created_at).first

        raise ValidationError, "domain_not_configured" if entra_id_integration.blank?
        raise ValidationError, "state_not_found" unless sso_state_issued_for?(entra_id_integration)

        result.entra_id_integration = entra_id_integration
      end

      def sso_integration
        result.entra_id_integration
      end

      def sso_login_method
        Organizations::AuthenticationMethods::ENTRA_ID
      end

      def check_invite(email)
        invite = Invite.pending.find_by(token: invite_token)

        raise ValidationError, "invite_not_found" if invite.blank?
        raise ValidationError, "invite_email_mismatch" if invite.email != email

        result.invite = invite
      end

      def query_entra_id_access_token
        params = {
          client_id: result.entra_id_integration.client_id,
          client_secret: result.entra_id_integration.client_secret,
          grant_type: "authorization_code",
          code:,
          redirect_uri: "#{Rails.application.config.lago_front_url}/auth/entra/callback",
          scope: "openid profile email"
        }

        params[:code_verifier] = sso_code_verifier if sso_code_verifier

        token_client = LagoHttpClient::Client.new(
          "https://#{result.entra_id_integration.host}/#{result.entra_id_integration.tenant_id}/oauth2/v2.0/token",
          max_response_bytes: MAX_RESPONSE_BYTES,
          block_private_addresses: true
        )
        response = sso_provider_request("token") { token_client.post_url_encoded(params, {}) } ||
          raise(ValidationError, "entra_id_request_error")
        result.entra_id_access_token = response["access_token"]
        @sso_id_token = response["id_token"]
      end

      # NOTE: Entra ID only returns the `email` claim when the account has a mail
      #       attribute and the claim is configured, so we fall back to
      #       `preferred_username` (the UPN). Comparison is case-insensitive as
      #       Entra ID casing is not guaranteed to match the typed email.
      def check_userinfo(email)
        userinfo_client = LagoHttpClient::Client.new(MICROSOFT_GRAPH_USERINFO_URL, max_response_bytes: MAX_RESPONSE_BYTES)
        userinfo_headers = {"Authorization" => "Bearer #{result.entra_id_access_token}"}
        response = sso_provider_request("userinfo") { userinfo_client.get(headers: userinfo_headers) } ||
          raise(ValidationError, "entra_id_request_error")

        response_email = response["email"] || response["preferred_username"]
        raise ValidationError, "entra_id_userinfo_error" unless response_email&.casecmp?(email)

        result.userinfo = response
      end

      # The check only observes: it logs its outcome and never changes the result of the callback.
      def check_id_token
        CheckIdTokenService.call(
          integration: result.entra_id_integration,
          id_token: sso_id_token,
          nonce: sso_nonce,
          userinfo: result.userinfo
        )
      end
    end

    class ValidationError < StandardError; end
  end
end
