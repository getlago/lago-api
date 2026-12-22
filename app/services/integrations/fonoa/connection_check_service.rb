# frozen_string_literal: true

module Integrations
  module Fonoa
    # Checks the API key with one draft calculation of a zero-amount line. A draft is never committed, so the
    # check leaves no transaction in Fonoa.
    class ConnectionCheckService < BaseService
      Result = BaseResult

      # SaaS, business use.
      TAX_CATEGORY_CODE = "fs_0504020000"
      COUNTRY = "fr"
      CURRENCY = "EUR"
      DESCRIPTION = "lago_connection_check"

      def initialize(integration:)
        @integration = integration

        super
      end

      def call
        # The key goes in an HTTP header, which cannot hold a line break or another control character.
        if integration.api_key.to_s.match?(/[[:cntrl:]]/)
          return result.single_validation_failure!(field: :api_key, error_code: "invalid_api_key")
        end

        calculation = Client.new(integration:).calculate(payload)

        # A 400 comes after Fonoa accepted the key: it refuses the sample line, which the account may not support.
        if calculation.success? || calculation.error.error_code == "validation"
          result
        elsif calculation.error.error_code == "invalid_api_key"
          result.single_validation_failure!(field: :api_key, error_code: "invalid_api_key")
        else
          result.fail_with_error!(calculation.error)
        end
      rescue TransientError => e
        result.third_party_failure!(third_party: Client::THIRD_PARTY, error_code: "service_unavailable", error_message: e.message)
      end

      private

      attr_reader :integration

      # No supplier id: Fonoa fails on an id it does not know, and the check runs before any billing entity is set up.
      def payload
        {
          supplier: {taxable: true, country: COUNTRY},
          customer: {taxable: false, country: COUNTRY},
          transaction: {
            currency: CURRENCY,
            price_includes_tax: false,
            date: Time.current.strftime(Client::TIMESTAMP_FORMAT),
            description: DESCRIPTION,
            items: [{id: "1", unit_price: Client.unit_price(0, CURRENCY), quantity: 1, tax_category_code: TAX_CATEGORY_CODE}]
          }
        }
      end
    end
  end
end
