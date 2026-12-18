# frozen_string_literal: true

module Integrations
  module Aggregator
    # NOTE: Checks that a Nango connection belongs to the organization of the integration, through the
    #       `organization_id` tag that the connect session gives to the connection. A connection without the
    #       tag, or linked to a different organization, is refused.
    #
    #       The response of GET /connections also carries the OAuth credentials: nothing from it but the
    #       tags may reach a result, a log or an error tracker, and neither may the connection id.
    class ClaimConnectionService < BaseService
      Result = BaseResult[:claimed]

      ORGANIZATION_TAG = "organization_id"
      REFUSED_LOG = "Nango connection claim refused"
      LOOKUP_FAILURE_LOG = "Nango connection claim failed"

      # backfill: tags a connection without an organization instead of refusing it, for the integrations that
      # already exist. It skips the scan of the other organizations' integrations: the rake task finds the
      # shared connection ids itself. dry_run: reads the connection without writing the tag.
      def initialize(integration:, backfill: false, dry_run: false)
        @backfill = backfill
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

        tags = connection_tags
        owner = tags[ORGANIZATION_TAG]

        if owner.blank?
          return refused("not_tagged") unless backfill

          tag_connection(tags) unless dry_run
          result.claimed = true
        elsif owner != integration.organization_id
          return refused("tagged_with_another_organization")
        end

        result
      rescue LagoHttpClient::HttpError => e
        log_failure(e, status: e.error_code)

        if e.error_code.to_i == 404
          result.third_party_failure!(
            third_party: "Nango",
            error_code: "connection_not_found",
            error_message: "Nango connection not found"
          )
        else
          lookup_failed
        end
      rescue *WRITE_ERRORS => e
        log_failure(e)
        lookup_failed
      end

      private

      attr_reader :backfill, :dry_run

      # A flagged QuickBooks integration must still be checked.
      def realm_id_mismatch_blocked?
        false
      end

      def http_client
        request_http_client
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

      def connection_tags
        response = http_client.get(headers:, params: {provider_config_key: provider_key})
        tags = response["tags"] if response.is_a?(Hash)

        tags.is_a?(Hash) ? tags : {}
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
