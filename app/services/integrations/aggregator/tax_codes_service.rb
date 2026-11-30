# frozen_string_literal: true

module Integrations
  module Aggregator
    class TaxCodesService < BaseRecordsService
      Result = BaseResult[:tax_codes]

      DECIMAL_RATE = /\A-?\d+(\.\d+)?\z/

      def call
        records = fetch_available_records(error_field: :tax_codes)
        return result if result.failure?

        result.tax_codes = replace_items(item_type: :tax, rows: tax_code_rows(records))
        result
      end

      private

      def tax_code_rows(records)
        records.uniq { |record| record["id"] }.map do |record|
          {
            organization_id: integration.organization_id,
            integration_id: integration.id,
            external_id: record["id"],
            external_name: record["name"],
            item_type: IntegrationItem.item_types[:tax],
            tax_rate: parse_tax_rate(record["total_rate"])
          }
        end
      end

      # Rails casts an invalid decimal string to 0, which would turn a broken rate into an accepted 0% code.
      def parse_tax_rate(total_rate)
        rate = total_rate.to_s
        DECIMAL_RATE.match?(rate) ? rate : nil
      end

      def model
        "TaxCode"
      end
    end
  end
end
