# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      class BaseService < Integrations::Aggregator::BaseService
        def initialize(invoice:)
          @invoice = invoice

          super(integration:)
        end

        private

        attr_reader :invoice

        delegate :customer, to: :invoice, allow_nil: true

        def integration
          return nil unless integration_customer

          integration_customer&.integration
        end

        def integration_customer
          @integration_customer ||=
            if invoice.is_a?(Invoice) || invoice.is_a?(PaymentRequest)
              invoice.accounting_integration_customer
            else
              customer&.accounting_integration_customer
            end
        end

        def payload
          Integrations::Aggregator::Invoices::Payloads::Factory.new_instance(
            integration_customer:,
            invoice:
          )
        end
      end
    end
  end
end
