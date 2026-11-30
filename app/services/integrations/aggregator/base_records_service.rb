# frozen_string_literal: true

module Integrations
  module Aggregator
    # NOTE: Reads records stored by a Nango sync through GET /records
    class BaseRecordsService < BaseService
      LIMIT = 450
      MAX_REQUESTS = 25

      def action_path
        "records"
      end

      private

      def model
        raise NotImplementedError
      end

      # QuickBooks deactivates items, accounts and customers instead of deleting them, so they must not reach the pickers.
      def unavailable_record?(record)
        return false unless integration.is_a?(Integrations::QuickbooksIntegration)

        record["active"] == false || record.dig("_nango_metadata", "deleted_at").present?
      end

      def fetch_records(limit: nil, cursor: nil)
        params = {model:, limit:, cursor:}.compact_blank

        http_client.get(headers:, params:)
      end

      # Returns the available records of every page, or fails when they do not fit in MAX_REQUESTS pages.
      def fetch_available_records(error_field:)
        records = []
        cursor = nil

        MAX_REQUESTS.times do
          response = fetch_records(limit: LIMIT, cursor:)
          records.concat(response["records"].reject { |record| unavailable_record?(record) })
          cursor = response["next_cursor"]

          return records if cursor.blank?
        end

        fetch_limit_failure(error_field:, fetched: records.size, max_items: MAX_REQUESTS * LIMIT)
      end

      def fetch_limit_failure(error_field:, fetched:, max_items:)
        Rails.logger.warn(
          "QuickBooks #{error_field.to_s.humanize(capitalize: false)} over the fetch limit " \
          "#{{integration_id: integration.id, fetched:}.to_json}"
        )
        result.single_validation_failure!(
          field: error_field,
          error_code: "too_many_#{error_field}",
          meta: {max_items:}
        )
      end

      # Replaces the integration items of one type. The integration row lock serializes concurrent refreshes,
      # which would otherwise both delete and then collide on the unique index when inserting.
      # Ids are unique per company, so the uniqueness validation adds nothing,
      # and a bulk insert keeps names out of the versions table.
      def replace_items(item_type:, rows:)
        ids = ActiveRecord::Base.transaction do
          integration.lock!
          integration.integration_items.where(item_type:).delete_all
          next [] if rows.empty?

          IntegrationItem.insert_all!(rows, returning: %w[id]).rows.flatten # rubocop:disable Rails/SkipsModelValidations
        end

        IntegrationItem.where(id: ids).in_order_of(:id, ids)
      end
    end
  end
end
