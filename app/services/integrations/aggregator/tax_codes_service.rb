# frozen_string_literal: true

module Integrations
  module Aggregator
    # NOTE: Reads the QuickBooks tax codes and tax rates through the default Nango query-entities action.
    #       Nango errors can carry the realm id, so none of them leaves this service: they become a failure
    #       with a fixed code and message.
    class TaxCodesService < BaseService
      include Concerns::ReplaceItemsConcern

      Result = BaseResult[:tax_codes]

      # QuickBooks returns at most 1000 rows per query.
      PAGE_SIZE = 1000
      MAX_REQUESTS = 25
      DECIMAL_RATE = /\A-?\d+(\.\d+)?\z/
      FETCH_FAILURE_LOG = "QuickBooks tax codes fetch failed"

      def action_name
        "query-entities"
      end

      def call
        tax_codes = query_entities("TaxCode")
        return result if result.failure?

        tax_rates = query_entities("TaxRate")
        return result if result.failure?

        rates = tax_rates.to_h { |tax_rate| [tax_rate["Id"], tax_rate["RateValue"]] }
        result.tax_codes = replace_items(item_type: :tax, rows: tax_code_rows(tax_codes, rates))
        result
      rescue LagoHttpClient::HttpError => e
        log_nango_failure(FETCH_FAILURE_LOG, e, status: e.error_code)
        raise throttling_error(:quickbooks) if quickbooks_rate_limited?(e)

        fetch_failed
      rescue *LOOKUP_ERRORS => e
        log_nango_failure(FETCH_FAILURE_LOG, e)
        fetch_failed
      end

      private

      # Returns every row of the entity, or fails when they do not fit in MAX_REQUESTS pages.
      def query_entities(entity)
        records = []

        MAX_REQUESTS.times do |page|
          throttle!(:quickbooks)

          query = "SELECT * FROM #{entity} STARTPOSITION #{page * PAGE_SIZE + 1} MAXRESULTS #{PAGE_SIZE}"
          body = JSON.parse(trigger_action({query:}).body)
          page_records = body["records"] if body.is_a?(Hash)
          return fetch_failed unless page_records.is_a?(Array)

          records.concat(page_records)
          return records if page_records.size < PAGE_SIZE
        end

        Rails.logger.warn(
          "QuickBooks tax codes over the fetch limit #{{integration_id: integration.id, fetched: records.size}.to_json}"
        )
        result.single_validation_failure!(
          field: :tax_codes,
          error_code: "too_many_tax_codes",
          meta: {max_items: MAX_REQUESTS * PAGE_SIZE}
        )
      end

      def tax_code_rows(tax_codes, rates)
        tax_codes.select { |tax_code| tax_code["Active"] == true }.uniq { |tax_code| tax_code["Id"] }.map do |tax_code|
          {
            organization_id: integration.organization_id,
            integration_id: integration.id,
            external_id: tax_code["Id"],
            external_name: tax_code["Name"],
            item_type: IntegrationItem.item_types[:tax],
            tax_rate: total_rate(tax_code, rates)
          }
        end
      end

      # The sum of the sales tax rates of the code. Nil when the code has no sales rate, or when a rate is unknown
      # or not a decimal: Rails casts an invalid decimal to 0, which would turn a broken rate into an accepted 0% code.
      def total_rate(tax_code, rates)
        details = tax_code.dig("SalesTaxRateList", "TaxRateDetail")
        return nil unless details.is_a?(Array) && details.any?

        details.sum(BigDecimal("0")) do |detail|
          rate = rates[detail.dig("TaxRateRef", "value")].to_s if detail.is_a?(Hash)
          return nil unless DECIMAL_RATE.match?(rate.to_s)

          BigDecimal(rate)
        end
      end

      def fetch_failed
        result.service_failure!(code: "tax_codes_fetch_failed", message: FETCH_FAILURE_LOG)
      end
    end
  end
end
