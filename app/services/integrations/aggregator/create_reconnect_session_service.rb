# frozen_string_literal: true

require "lago_http_client"

module Integrations
  module Aggregator
    # NOTE: Creates a Nango reconnect session bound to an existing connection of the organization. The front
    #       exchanges the short-lived token to re-authorize that one connection; Nango keeps its id and tags it
    #       with the organization id, the same mechanism CreateConnectSessionService uses on creation.
    #       The token reaches the front only, never a log.
    class CreateReconnectSessionService < ::BaseService
      Result = BaseResult[:token, :expires_at, :provider_config_key]

      ENDPOINT_URL = "#{BaseService::BASE_URL}connect/sessions/reconnect"
      FAILURE_LOG = "Nango reconnect session creation failed"

      # integration: an existing Nango integration of the organization. The connection to re-authorize comes
      # from its own record, never from the request, so the holder of a connection id cannot reconnect it.
      def initialize(integration:)
        @integration = integration

        super
      end

      def call
        return result.not_found_failure!(resource: "integration") unless integration

        unless provider_config_key
          return result.single_validation_failure!(field: :id, error_code: "value_is_invalid")
        end

        return result.not_found_failure!(resource: "nango_connection") if integration.connection_id.blank?

        return result.forbidden_failure! unless License.premium?

        unless integration_enabled?
          return result.forbidden_failure!(code: "premium_integration_missing")
        end

        # Verify the connection still belongs to the organization before re-issuing a session, the same
        # ownership check creation runs: a connection tagged by another organization, or whose id another
        # organization uses, is refused. tag_if_unowned claims an untagged connection (a legacy one, or one
        # on an instance that never ran the backfill) when no other organization uses its id, so it can
        # reconnect. The tags are read without refreshing the OAuth token, the state a reconnect repairs.
        claim = ClaimConnectionService.call(integration:, tag_if_unowned: true)
        return result.fail_with_error!(claim.error) unless claim.success?

        response = http_client.post_with_response(body, headers)
        # An empty body is not valid JSON: it is rescued like any unreadable answer.
        data = JSON.parse(response.body.to_s)["data"]

        if data.is_a?(Hash) && data["token"].present?
          result.token = data["token"]
          result.expires_at = Time.zone.parse(data["expires_at"].to_s)
          result.provider_config_key = provider_config_key
          result
        else
          log_failure(nil)
          session_failed
        end
      rescue LagoHttpClient::HttpError => e
        log_failure(e, status: e.error_code)
        session_failed
      rescue *BaseService::WRITE_ERRORS => e
        log_failure(e)
        session_failed
      end

      private

      attr_reader :integration

      # The Organization::INTEGRATIONS name of the integration, nil when it does not authorize through Nango.
      def integration_type
        @integration_type ||= BaseService::NANGO_INTEGRATION_TYPES.key(integration.type)
      end

      # The same access rules as the create service of each integration.
      def integration_enabled?
        return true if Organization::NON_PREMIUM_INTEGRATIONS.include?(integration_type.to_s)

        integration.organization.public_send(:"#{integration_type}_enabled?")
      end

      def provider_config_key
        return unless integration_type

        sandbox = integration.is_a?(::Integrations::QuickbooksIntegration) && integration.sandbox?
        @provider_config_key ||= BaseService.provider_config_key(integration.type, sandbox:)
      end

      # tags replace the connection's tags when non-empty, so the organization id is re-asserted here to keep
      # ClaimConnectionService able to verify ownership after a reconnect.
      def body
        {
          connection_id: integration.connection_id,
          integration_id: provider_config_key,
          tags: {ClaimConnectionService::ORGANIZATION_TAG => integration.organization_id}
        }
      end

      def headers
        {"Authorization" => "Bearer #{BaseService.nango_secret_key}"}
      end

      # It runs inside a GraphQL request: short timeouts, and no retry of a POST.
      def http_client
        LagoHttpClient::Client.new(ENDPOINT_URL, open_timeout: 5, read_timeout: 10, write_timeout: 10, max_retries: 0)
      end

      # Never the response body or the connection id: they can hold OAuth credentials or the session token.
      def log_failure(error, status: nil)
        details = {
          organization_id: integration.organization_id,
          integration_id: integration.id,
          provider_config_key:,
          error: error&.class&.name,
          status:
        }.compact

        Rails.logger.warn("#{FAILURE_LOG} #{details.to_json}")
      end

      def session_failed
        result.third_party_failure!(
          third_party: "Nango",
          error_code: "reconnect_session_failed",
          error_message: "Nango reconnect session creation failed"
        )
      end
    end
  end
end
