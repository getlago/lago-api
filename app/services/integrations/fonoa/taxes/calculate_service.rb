# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Asks Fonoa for the taxes of an invoice and maps them to one TaxResult per line.
      class CalculateService < BaseService
        Result = BaseResult[:fees, :calculation_id]

        def initialize(invoice:, fees:, finalized:, issuing_date: nil)
          @invoice = invoice
          @fees = fees
          @finalized = finalized
          @issuing_date = issuing_date

          super
        end

        def call
          if taxable_fees.empty?
            result.fees = []
            return result
          end

          unless payload.lines.sum(&:amount_cents) == invoice.sub_total_excluding_taxes_amount_cents
            return result.service_failure!(code: "amount_mismatch", message: "Fonoa lines do not add up to the invoice subtotal")
          end

          client_result = Integrations::Fonoa::Client.new(integration:).calculate(payload.body)
          unless client_result.success?
            # The invoice records Fonoa's own error code, which a third party failure names error_code.
            error = client_result.error
            return result.service_failure!(code: error.try(:error_code) || error.code, message: error.error_message)
          end

          calculation = client_result.calculation
          result.fees = ResponseMapper.new(payload:, calculation:).call
          result.calculation_id = calculation.dig("data", "id")

          if finalized
            # Without the id, a finalized invoice would never be committed to Fonoa.
            if result.calculation_id.blank?
              return result.service_failure!(code: "calculation_id_missing", message: "Fonoa returned no calculation id")
            end

            store_calculation_id
          end

          result
        rescue Integrations::Fonoa::Taxes::Error => e
          result.service_failure!(code: e.code, message: e.message)
        end

        private

        attr_reader :invoice, :fees, :finalized, :issuing_date

        def integration_customer
          @integration_customer ||= invoice.customer.fonoa_customer
        end

        def integration
          integration_customer.integration
        end

        # A new calculation for the same invoice replaces the stored one: only the last one matches its taxes.
        def store_calculation_id
          IntegrationResource
            .find_or_initialize_by(organization_id: invoice.organization_id, integration:, syncable: invoice, resource_type: :invoice)
            .update!(external_id: result.calculation_id)
        end

        def payload
          @payload ||= Payload.new(integration:, integration_customer:, invoice:, fees: taxable_fees, finalized:, issuing_date:)
        end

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
