# frozen_string_literal: true

module Auth
  module Okta
    class CheckIdTokenService < Auth::CheckSsoIdTokenService
      # An organization with its own domain as host can still issue tokens under its Okta domain.
      OKTA_DOMAINS = %w[okta.com oktapreview.com okta-emea.com okta-gov.com].freeze

      private

      def signing_keys(kid)
        provider_keys.signing_keys("https://#{integration.host}/oauth2/v1/keys", kid:)
      end

      def issuer_accepted?(claims, _verifying_keys)
        accepted_issuers.include?(claims["iss"])
      end

      def client_id?(value)
        value == integration.client_id
      end

      def accepted_issuers
        organization_name = integration.organization_name.downcase
        hosts = [integration.host.downcase, *OKTA_DOMAINS.map { |domain| "#{organization_name}.#{domain}" }]
        hosts.map { |host| "https://#{host}" }
      end
    end
  end
end
