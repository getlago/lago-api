# frozen_string_literal: true

module Integrations
  module Fonoa
    class ImportTaxCodesService < BaseService
      include Integrations::Aggregator::Concerns::ReplaceItemsConcern

      Result = BaseResult[:added, :removed, :tax_items]

      def initialize(integration_id:, codes:, dry_run: true)
        @integration_id = integration_id
        @codes = codes
        @dry_run = dry_run
        super
      end

      def call
        return result.not_found_failure!(resource: "integration") unless integration
        unless integration.is_a?(Integrations::FonoaIntegration)
          return result.single_validation_failure!(field: :integration_id, error_code: "value_is_invalid")
        end

        entries = normalized_entries
        return result if result.failure?

        stored_codes = integration.integration_items.where(item_type: :tax).pluck(:external_id)
        file_codes = entries.map { |entry| entry[:code] }
        result.added = (file_codes - stored_codes).sort
        result.removed = (stored_codes - file_codes).sort
        return result if dry_run

        result.tax_items = replace_items(item_type: :tax, rows: rows(entries))
        result
      end

      private

      attr_reader :integration_id, :codes, :dry_run

      def integration
        return @integration if defined?(@integration)

        @integration = Integrations::BaseIntegration.find_by(id: integration_id)
      end

      def normalized_entries
        entries = codes.map { |row| {code: row[:code].to_s.strip, label: row[:label].to_s.strip} }

        if entries.any? { |entry| entry[:code].empty? }
          result.single_validation_failure!(field: :code, error_code: "value_is_mandatory")
        elsif entries.uniq { |entry| entry[:code] }.size != entries.size
          result.single_validation_failure!(field: :code, error_code: "value_already_exist")
        end

        entries
      end

      def rows(entries)
        entries.map do |entry|
          {
            organization_id: integration.organization_id,
            integration_id: integration.id,
            item_type: IntegrationItem.item_types[:tax],
            external_id: entry[:code],
            external_name: entry[:label]
          }
        end
      end
    end
  end
end
