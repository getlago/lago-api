# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module Invoices
        module Payloads
          class Anrok < Integrations::Aggregator::Taxes::BasePayload
            def initialize(integration:, customer:, invoice:, integration_customer:, fees: [])
              super(integration:, billing_entity: customer.billing_entity)

              @customer = customer
              @integration_customer = integration_customer
              @invoice = invoice
              @fees = fees
            end

            def body
              shipping = customer.effective_shipping_address

              [
                {
                  "issuing_date" => issuing_date,
                  "currency" => invoice.currency,
                  "contact" => {
                    "external_id" => integration_customer&.external_customer_id || customer.external_id,
                    "name" => customer.name,
                    "address_line_1" => shipping[:address_line1],
                    "city" => shipping[:city],
                    "zip" => shipping[:zipcode],
                    "country" => shipping[:country],
                    "taxable" => customer.tax_identification_number.present?,
                    "tax_number" => customer.tax_identification_number
                  },
                  "fees" => fees.map { |fee| fee_item(fee) },
                  "tax_date" => issuing_date
                }
              ]
            end

            def fee_item(fee)
              {
                "item_key" => fee.item_key,
                "item_id" => fee.id || fee.item_id,
                "item_code" => mapped_item(fee)&.external_id,
                "amount_cents" => amounts_cents.fetch(fee)
              }
            end

            private

            attr_reader :customer, :integration_customer, :invoice, :fees

            def amounts_cents
              @amounts_cents ||= ChargeFeeGroup.amounts_cents(fees)
            end

            def issuing_date
              # NOTE: Anrok API requires issuing date to be 30 days in the future at  most.
              [invoice.issuing_date, 30.days.from_now.to_date].min
            end
          end
        end
      end
    end
  end
end
