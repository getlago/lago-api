# frozen_string_literal: true

module Integrations
  module Aggregator
    # NOTE: Checks that a Nango connection belongs to the organization of the integration, through the
    #       `organization_id` tag that the connect session gives to the connection. A connection without the
    #       tag, or linked to a different organization, is refused.
    #
    #       The tags are read from the list endpoint, which returns them without the OAuth credentials and,
    #       unlike GET /connections/:id, without refreshing the token. Still, nothing read from Nango but the
    #       tags may reach a result, a log or an error tracker, and neither may the connection id.
    class ClaimConnectionService < BaseService
      Result = BaseResult[:claimed]

      ORGANIZATION_TAG = "organization_id"
      LIST_ENDPOINT_URL = "#{BaseService::BASE_URL}connections"
      REFUSED_LOG = "Nango connection claim refused"
      LOOKUP_FAILURE_LOG = "Nango connection claim failed"

      # backfill: tags a connection without an organization instead of refusing it, for the integrations that
      # already exist. It skips the scan of the other organizations' integrations: the rake task finds the
      # shared connection ids itself. tag_if_unowned: same tagging, but keeps that scan, so a reconnect can
      # claim an untagged connection whose id no other organization uses. dry_run: reads without writing.
      def initialize(integration:, backfill: false, tag_if_unowned: false, dry_run: false)
        @backfill = backfill
        @tag_if_unowned = tag_if_unowned
        @dry_run = dry_run

        super(integration:)
      end

      def action_path
        "connections/#{ERB::Util.url_encode(integration.connection_id)}"
      end

      def call
        result.claimed = false
        return result if integration.connection_id.blank?
        return refused("used_by_another_organization") if !backfill && used_by_another_organization?

        connection = fetch_connection
        return connection_not_found if connection.nil?

        tags = connection["tags"].is_a?(Hash) ? connection["tags"] : {}
        owner = tags[ORGANIZATION_TAG]

        if owner.blank?
          return refused("not_tagged") unless backfill || tag_if_unowned

          tag_connection(tags) unless dry_run
          result.claimed = true
        elsif owner != integration.organization_id
          return refused("tagged_with_another_organization")
        end

        result
      rescue LagoHttpClient::HttpError => e
        log_failure(e, status: e.error_code)
        (e.error_code.to_i == 404) ? connection_not_found : lookup_failed
      rescue *WRITE_ERRORS => e
        log_failure(e)
        lookup_failed
      end

      private

      attr_reader :backfill, :tag_if_unowned, :dry_run

      # A flagged QuickBooks integration must still be checked.
      def realm_id_mismatch_blocked?
        false
      end

      # The connection id is encrypted, so the rows are compared in Ruby, loading only the columns the check needs.
      def used_by_another_organization?
        Integrations::BaseIntegration
          .where(type: NANGO_INTEGRATION_TYPES.values)
          .where.not(organization_id: integration.organization_id)
          .select(:id, :type, :organization_id, :secrets)
          .find_each
          .any? { |other| other.connection_id == integration.connection_id }
      end

      # Reads the connection from GET /connections, which lists it without credentials and without refreshing the
      # OAuth token, so a connection whose token is revoked or expired is still verified (and claimed) here.
      # Returns nil when Nango has no connection of this provider for the id (the list answers 200 with an empty
      # or non-matching set, never 404).
      def fetch_connection
        client = LagoHttpClient::Client.new(
          LIST_ENDPOINT_URL, open_timeout: 5, read_timeout: 10, write_timeout: 10, max_retries: 0
        )
        response = client.get(headers:, params: {connectionId: integration.connection_id})

        connection_from(response)
      end

      # The list filters on the id only and can return several connections sharing it across integrations. Nango
      # keys a connection by id and provider config key, so only an exact provider match is this integration's
      # connection: a result under another key belongs to another integration and its tags are not read.
      def connection_from(response)
        return unless response.is_a?(Hash)

        Array(response["connections"]).find do |connection|
          connection.is_a?(Hash) && connection["provider_config_key"] == provider_key
        end
      end

      def connection_not_found
        result.third_party_failure!(
          third_party: "Nango",
          error_code: "connection_not_found",
          error_message: "Nango connection not found"
        )
      end

      # PATCH replaces the whole tag object: the other tags are kept.
      def tag_connection(tags)
        url = "#{endpoint_url}?#{URI.encode_www_form(provider_config_key: provider_key)}"
        client = LagoHttpClient::Client.new(url, open_timeout: 5, read_timeout: 10, write_timeout: 10, max_retries: 0)

        client.patch_with_response({tags: tags.merge(ORGANIZATION_TAG => integration.organization_id)}, headers)
      end

      def refused(reason)
        details = {
          organization_id: integration.organization_id,
          integration_id: integration.id,
          provider_config_key: provider_key,
          reason:
        }.compact

        Rails.logger.warn("#{REFUSED_LOG} #{details.to_json}")
        result.forbidden_failure!(code: "connection_not_owned")
      end

      def log_failure(error, status: nil)
        details = {
          organization_id: integration.organization_id,
          provider_config_key: provider_key,
          error: error.class.name,
          status:
        }.compact

        Rails.logger.warn("#{LOOKUP_FAILURE_LOG} #{details.to_json}")
      end

      def lookup_failed
        result.third_party_failure!(
          third_party: "Nango",
          error_code: "connection_lookup_failed",
          error_message: "Nango connection lookup failed"
        )
      end
    end
  end
end
