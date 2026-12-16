# frozen_string_literal: true

module Integrations
  module Aggregator
    # NOTE: Replaces the credentials of an existing Nango connection (API_KEY for Anrok, TBA for NetSuite)
    #       through POST /connections, keeping its connection id. It runs inside a GraphQL request, so the
    #       HTTP client has short timeouts and no retry, and no credential reaches a result or a log.
    class UpdateConnectionCredentialsService < BaseService
      Result = BaseResult

      UPDATE_FAILURE_MESSAGE = "Nango connection credentials update failed"

      def initialize(integration:, credentials:)
        @credentials = credentials

        super(integration:)
      end

      def action_path
        "connections"
      end

      def call
        http_client.post_with_response(body, headers)

        result
      rescue LagoHttpClient::HttpError => e
        log_nango_failure(UPDATE_FAILURE_MESSAGE, e, status: e.error_code)
        update_failed
      # These can hit while the POST body is sent or its response read; they are not lookup errors.
      rescue *LOOKUP_ERRORS, Net::WriteTimeout, Errno::EPIPE, IOError, Net::HTTPBadResponse => e
        log_nango_failure(UPDATE_FAILURE_MESSAGE, e)
        update_failed
      end

      private

      attr_reader :credentials

      def http_client
        request_http_client
      end

      # NOTE: No other caller sends these bodies, so their shape is checked in staging QA.
      def body
        payload = {
          provider_config_key: provider_key,
          connection_id: integration.connection_id,
          credentials: nango_credentials,
          # Nango replaces the tags of the connection on every POST, and clears them when none are sent.
          tags: {ClaimConnectionService::ORGANIZATION_TAG => integration.organization_id}
        }

        # Nango refuses a TBA connection without connection_config.accountId, even when only a secret changes.
        if integration.is_a?(::Integrations::NetsuiteIntegration)
          payload.merge(connection_config: {accountId: credentials.fetch(:account_id)})
        else
          payload
        end
      end

      def nango_credentials
        case integration
        when ::Integrations::AnrokIntegration
          {type: "API_KEY", apiKey: credentials[:api_key]}
        when ::Integrations::NetsuiteIntegration
          {
            type: "TBA",
            token_id: credentials[:token_id],
            token_secret: credentials[:token_secret],
            config_override: {client_id: credentials[:client_id], client_secret: credentials[:client_secret]}
          }
        else
          raise ArgumentError, "Nango credentials update is not supported for #{integration.type}"
        end
      end

      # A fixed message: the Nango error body can echo the credentials.
      def update_failed
        result.third_party_failure!(
          third_party: "Nango",
          error_code: "connection_update_failed",
          error_message: UPDATE_FAILURE_MESSAGE
        )
      end
    end
  end
end
