# frozen_string_literal: true

module Integrations
  module Xero
    module Invoices
      class CreateService < Integrations::Sync::BaseService
        ACTION = "xero-create-invoice"
        RESOURCE_TYPE = :invoice

        private

        def payload
          Integrations::Aggregator::Invoices::Payloads::Xero.new(integration_customer: link, invoice: record).body
        end

        # The action answers the id as a string, or a hash that lists the invoices Xero accepted and refused.
        def external_id_from(response)
          return response unless response.is_a?(Hash)

          external_id = response["succeededInvoices"]&.first.try(:[], "id")
          return external_id if external_id

          errors = response["failedInvoices"]&.first.try(:[], "validation_errors") || []
          raise Lago::Integrations::Errors::Refused.new(
            code: "Validation error",
            message: errors.map { it["Message"] }.join(". ")
          )
        end
      end
    end
  end
end
