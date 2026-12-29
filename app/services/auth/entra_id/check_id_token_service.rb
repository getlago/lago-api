# frozen_string_literal: true

module Auth
  module EntraId
    class CheckIdTokenService < Auth::CheckSsoIdTokenService
      # Published in the issuer of a shared tenant, in place of the tenant of the user.
      TENANT_ID_PLACEHOLDER = "{tenantid}"
      TENANT_ID_FORMAT = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

      private

      def signing_keys(kid)
        provider_keys.signing_keys(discovery["jwks_uri"], kid:) if discovery
      end

      # A shared tenant can publish keys that are each limited to one issuer.
      def issuer_accepted?(claims, verifying_keys)
        issuer_matches?(discovery["issuer"], claims) &&
          verifying_keys.any? { |key| key["issuer"].nil? || issuer_matches?(key["issuer"], claims) }
      end

      # The client id is a GUID, so its casing does not matter.
      def client_id?(value)
        # `casecmp?` raises on a String that is not valid UTF-8.
        value.is_a?(String) && value.casecmp(integration.client_id) == 0
      end

      def issuer_matches?(published_issuer, claims)
        issuer = claims["iss"]
        # A token without issuer and tenant must not match the nil of `issuer_of_tenant`.
        issuer.is_a?(String) && issuer == issuer_of_tenant(published_issuer, claims["tid"])
      end

      # Returns nil when the issuer needs a tenant and the token has no valid one.
      def issuer_of_tenant(published_issuer, tenant_id)
        if published_issuer.is_a?(String) && published_issuer.include?(TENANT_ID_PLACEHOLDER)
          published_issuer.sub(TENANT_ID_PLACEHOLDER, tenant_id) if tenant_id?(tenant_id)
        else
          published_issuer
        end
      end

      def tenant_id?(value)
        value.is_a?(String) && value.valid_encoding? && value.match?(TENANT_ID_FORMAT)
      end

      # With the appid, Microsoft also publishes the keys of an application that has its own.
      def discovery
        @discovery ||= begin
          query = {appid: integration.client_id}.to_query
          provider_keys.discovery(
            "https://#{integration.host}/#{integration.tenant_id}/v2.0/.well-known/openid-configuration?#{query}"
          )
        end
      end
    end
  end
end
