# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Asks Fonoa for the taxes of a draft and maps them to one TaxResult per line.
      # A draft calculation has no transaction id, so Fonoa records nothing, and Lago stores nothing.
      class CalculateService < BaseService
        Result = BaseResult[:fees]

        def initialize(invoice:, fees:)
          @invoice = invoice
          @fees = fees

          super
        end

        def call
          if integration_customer.nil? || taxable_fees.empty?
            result.fees = []
            return result
          end

          calculation = cache.call { request_calculation }
          return fail_with(code: client_error.error_code, message: client_error.error_message) if calculation.nil?

          result.fees = ResponseMapper.new(payload:, calculation:).call
          result
        rescue Integrations::Fonoa::Taxes::Error => e
          fail_with(code: e.code, message: e.message)
        end

        private

        attr_reader :invoice, :fees, :client_error

        delegate :customer, to: :invoice

        # Read in memory: an invoice preview builds an unsaved customer whose link is not stored.
        def integration_customer
          @integration_customer ||= customer.integration_customers.find { |link| link.is_a?(IntegrationCustomers::FonoaCustomer) }
        end

        def integration
          integration_customer.integration
        end

        def payload
          @payload ||= Payload.new(integration:, integration_customer:, invoice:, fees: taxable_fees)
        end

        def cache
          DraftTaxesCacheService.new(integration:, payload: payload.body)
        end

        # Returns nil when Fonoa refuses the request. A refused answer raises in the mapper,
        # so neither is stored in the cache.
        def request_calculation
          client_result = Integrations::Fonoa::Client.new(integration:).calculate(payload.body)
          unless client_result.success?
            @client_error = client_result.error
            return
          end

          ResponseMapper.new(payload:, calculation: client_result.calculation).call
          client_result.calculation
        end

        def fail_with(code:, message:)
          deliver_tax_error_webhook(code:, message:) if notify_tax_error?
          result.service_failure!(code:, message:)
        end

        # A preview customer is not stored, and a refused credit purchase hears of it when its close commits.
        def notify_tax_error?
          customer.persisted? && !invoice.credit_purchase?
        end

        def deliver_tax_error_webhook(code:, message:)
          SendWebhookJob.perform_later(
            "customer.tax_provider_error",
            customer,
            **Integrations::Aggregator::BaseService.tax_error_webhook_options(integration:, code:, message:)
          )
        end

        # A fee with no taxable base incurs no tax and is left out. One fee stands in for an invoice
        # with nothing taxable, as for the other providers.
        def taxable_fees
          @taxable_fees ||= ordered_fees.select(&:taxable?).presence || Array(ordered_fees.first)
        end

        def ordered_fees
          @ordered_fees ||= fees.sort_by.with_index do |fee, index|
            [fee.created_at || Time.at(0).utc, fee.id.to_s, index]
          end
        end
      end
    end
  end
end
