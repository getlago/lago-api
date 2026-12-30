# frozen_string_literal: true

require "lago_http_client"

module Integrations
  module Aggregator
    # NOTE: Creates a Nango connect session for the organization. The front exchanges the short-lived token
    #       for a connection, which Nango tags with the organization id.
    #       The token lets its holder create one connection: it reaches the front only, never a log.
    class CreateConnectSessionService < ::BaseService
      Result = BaseResult[:token, :expires_at, :provider_config_key]

      ENDPOINT_URL = "#{BaseService::BASE_URL}connect/sessions"
      FAILURE_LOG = "Nango connect session creation failed"

      # integration_type: an Organization::INTEGRATIONS name. The API picks the Nango provider config key, the
      # same one Integrations::Aggregator::BaseService uses afterwards, and returns it for the front to authorize.
      def initialize(organization:, integration_type:, sandbox: false)
        @organization = organization
        @integration_type = integration_type
        @sandbox = sandbox

        super
      end

      def call
        return result.not_found_failure!(resource: "organization") unless organization

        unless provider_config_key
          return result.single_validation_failure!(field: :integration_type, error_code: "value_is_invalid")
        end

        return result.forbidden_failure! unless License.premium?

        unless integration_enabled?
          return result.forbidden_failure!(code: "premium_integration_missing")
        end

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

      attr_reader :organization, :integration_type, :sandbox

      # The same access rules as the create service of each integration.
      def integration_enabled?
        return true if Organization::NON_PREMIUM_INTEGRATIONS.include?(integration_type.to_s)

        organization.public_send(:"#{integration_type}_enabled?")
      end

      def provider_config_key
        type = BaseService::NANGO_INTEGRATION_TYPES[integration_type.to_s]
        return unless type

        @provider_config_key ||= BaseService.provider_config_key(type, sandbox: ActiveModel::Type::Boolean.new.cast(sandbox))
      end

      def body
        {
          tags: {ClaimConnectionService::ORGANIZATION_TAG => organization.id},
          allowed_integrations: [provider_config_key]
        }
      end

      def headers
        {"Authorization" => "Bearer #{BaseService.nango_secret_key}"}
      end

      # It runs inside a GraphQL request: short timeouts, and no retry of a POST.
      def http_client
        LagoHttpClient::Client.new(ENDPOINT_URL, open_timeout: 5, read_timeout: 10, write_timeout: 10, max_retries: 0)
      end

      # Never the response body: it holds the session token.
      def log_failure(error, status: nil)
        details = {
          organization_id: organization.id,
          provider_config_key:,
          error: error&.class&.name,
          status:
        }.compact

        Rails.logger.warn("#{FAILURE_LOG} #{details.to_json}")
      end

      def session_failed
        result.third_party_failure!(
          third_party: "Nango",
          error_code: "connect_session_failed",
          error_message: "Nango connect session creation failed"
        )
      end
    end
  end
end
