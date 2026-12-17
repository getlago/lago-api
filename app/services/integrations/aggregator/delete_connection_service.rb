# frozen_string_literal: true

module Integrations
  module Aggregator
    # NOTE: Deletes the Nango connection of a destroyed integration, with the credentials it holds and its syncs.
    #       Best effort: it runs inside a GraphQL request, so the HTTP client has short timeouts and no retry,
    #       and a failure never fails the destroy. Only the organization id, the provider config key,
    #       the error class and the status may reach a log.
    class DeleteConnectionService < BaseService
      Result = BaseResult

      DELETE_FAILURE_MESSAGE = "Nango connection deletion failed"
      UNKNOWN_CONNECTION_CODE = "unknown_connection"

      def action_path
        "connection/#{ERB::Util.url_encode(integration.connection_id)}"
      end

      def call
        return result if integration.connection_id.blank?
        return result if connection_shared?

        http_client.delete(headers:, params: {provider_config_key: provider_key})
        result
      rescue LagoHttpClient::HttpError => e
        unless already_deleted?(e)
          log_nango_failure(DELETE_FAILURE_MESSAGE, e, status: e.error_code)
        end

        result
      rescue => e
        # Deliberately broad: a Nango failure, a timeout or a connect error must never fail the destroy.
        log_nango_failure(DELETE_FAILURE_MESSAGE, e)
        result
      end

      private

      # Deleting a QuickBooks connection must reach Nango even when it points at another company.
      def realm_id_mismatch_blocked?
        false
      end

      # Nango answers the deletion of an unknown connection with a 400.
      def already_deleted?(error)
        error.error_code.to_i == 404 || code(error) == UNKNOWN_CONNECTION_CODE
      end

      def http_client
        # max_retries: 0 turns off Net::HTTP's own retry of an idempotent DELETE after a read timeout.
        LagoHttpClient::Client.new(endpoint_url, open_timeout: 5, read_timeout: 10, write_timeout: 10, max_retries: 0)
      end

      # Across organizations: a connection id is global in Nango, so another integration of the same type may
      # still use it. Nango identifies a connection by its id and its provider config key, so the other types do not matter.
      # The id is encrypted, so the rows are compared in Ruby, loading only the columns the check needs.
      def connection_shared?
        integration.class.where.not(id: integration.id).select(:id, :type, :secrets).find_each.any? do |other|
          other.connection_id == integration.connection_id
        end
      end
    end
  end
end
