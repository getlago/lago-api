# frozen_string_literal: true

module Integrations
  module Aggregator
    # NOTE: Deletes the Nango connection of an integration, with the credentials it holds and its syncs: on the destroy
    #       of an integration, and for every Nango-backed integration of an organization being purged.
    #       Best effort by default: it runs inside a GraphQL request, so the HTTP client has short timeouts and no
    #       retry, and a failure never fails the destroy. With `raise_errors`, a failure raises DeletionFailed
    #       instead, as nothing will be left to find the connection by. Only the organization id, the provider
    #       config key, the error class and the status may reach a log or an error.
    class DeleteConnectionService < BaseService
      Result = BaseResult

      DELETE_FAILURE_MESSAGE = "Nango connection deletion failed"
      UNKNOWN_CONNECTION_CODE = "unknown_connection"

      class DeletionFailed < StandardError
        # The status Nango answered, nil for a timeout or a connection error: a purge retries only a 429, a 5xx or nil.
        attr_reader :http_status

        def initialize(message = nil, http_status: nil)
          @http_status = http_status
          super(message)
        end
      end

      # `excluded_organization_ids` are organizations being purged together, whose integrations do not keep a shared
      # connection alive.
      def initialize(integration:, excluded_organization_ids: [], raise_errors: false)
        @excluded_organization_ids = excluded_organization_ids
        @raise_errors = raise_errors
        super(integration:)
      end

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
          delete_failed(e, status: e.error_code)
        end

        result
      rescue => e
        # Deliberately broad: a Nango failure, a timeout or a connect error must never fail the destroy.
        delete_failed(e)
        result
      end

      private

      attr_reader :excluded_organization_ids, :raise_errors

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
        others = integration.class.where.not(id: integration.id).where.not(organization_id: excluded_organization_ids)
        others.select(:id, :type, :secrets).find_each.any? do |other|
          other.connection_id == integration.connection_id
        end
      end

      # Never the response body, the headers or the connection id: they can hold OAuth credentials.
      def delete_failed(error, status: nil)
        if raise_errors
          details = {organization_id: integration.organization_id, provider_config_key: provider_key, error: error.class.name, status:}.compact
          raise DeletionFailed.new("#{DELETE_FAILURE_MESSAGE} #{details.to_json}", http_status: status&.to_i), cause: nil
        end

        log_nango_failure(DELETE_FAILURE_MESSAGE, error, status:)
      end
    end
  end
end
