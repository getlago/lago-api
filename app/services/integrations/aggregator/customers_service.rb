# frozen_string_literal: true

module Integrations
  module Aggregator
    class CustomersService < BaseRecordsService
      Result = BaseResult[:customers]

      def call
        records = fetch_available_records(error_field: :customers)
        return result if result.failure?

        result.customers = replace_items(item_type: :customer, rows: customer_rows(records))
        result
      end

      private

      def customer_rows(records)
        records.uniq { |record| record["id"] }.map do |record|
          {
            organization_id: integration.organization_id,
            integration_id: integration.id,
            external_id: record["id"],
            external_name: record["display_name"],
            item_type: IntegrationItem.item_types[:customer]
          }
        end
      end

      def model
        "Customer"
      end
    end
  end
end
