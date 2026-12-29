# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module Invoices
        # Runs in the transaction that finalizes an invoice taxed by a provider. Anrok and Avalara commit when they
        # calculate, so they are skipped: Fonoa reports a calculation only once it is committed.
        class AfterFinalizeService < ::BaseService
          Result = BaseResult

          def initialize(invoice:)
            @invoice = invoice

            super
          end

          def call
            return result unless invoice.finalized?
            return result unless fonoa_integration

            # A draft calculation (credit purchase, gated or regenerated invoice) stores none.
            Integrations::Fonoa::Taxes::CommitJob.perform_after_commit(invoice) if calculation_stored?

            result
          end

          private

          attr_reader :invoice

          def fonoa_integration
            tax_customer = invoice.customer.tax_customer
            tax_customer.integration if tax_customer.is_a?(IntegrationCustomers::FonoaCustomer)
          end

          def calculation_stored?
            IntegrationResource.exists?(syncable: invoice, integration: fonoa_integration, resource_type: :invoice)
          end
        end
      end
    end
  end
end
