# frozen_string_literal: true

module Auth
  module Okta
    class CheckIdTokenService < Auth::CheckSsoIdTokenService
      private

      def issuer_accepted?(claims, _verifying_keys)
        claims["iss"] == discovery["issuer"]
      end

      def client_id?(value)
        value == integration.client_id
      end

      # Each Okta application chooses its issuer: the Okta domain, the custom domain or the domain of the request.
      # With the client_id, Okta publishes the issuer of this application.
      def discovery_url
        query = {client_id: integration.client_id}.to_query
        "https://#{integration.host}/.well-known/openid-configuration?#{query}"
      end
    end
  end
end
