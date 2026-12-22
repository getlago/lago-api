# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Records on the invoice that Fonoa did not commit its transaction, and tells the organization as the other tax
      # providers do.
      class RecordCommitFailureService < BaseService
        Result = BaseResult

        def initialize(invoice:, message:, error_code: nil)
          @invoice = invoice
          @message = message
          @error_code = error_code

          super
        end

        def call
          Invoices::ProviderTaxes::RecordTaxErrorService.call!(invoice:, code: CommitService::COMMIT_FAILED, message:)

          SendWebhookJob.perform_after_commit(
            "customer.tax_provider_error",
            invoice.customer,
            **Integrations::Aggregator::BaseService.tax_error_webhook_options(
              integration:,
              code: error_code || CommitService::COMMIT_FAILED,
              message:
            )
          )

          result
        end

        private

        attr_reader :invoice, :message, :error_code

        # The integration that holds the calculation, which stays when the customer is linked to another one.
        def integration
          IntegrationResource
            .joins(:integration)
            .where(
              organization_id: invoice.organization_id,
              syncable: invoice,
              resource_type: :invoice,
              integrations: {type: "Integrations::FonoaIntegration"}
            )
            .order(:created_at)
            .first
            &.integration
        end
      end
    end
  end
end
