# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module CreditNotes
        module Payloads
          class Avalara < Integrations::Aggregator::Taxes::BasePayload
            def initialize(integration:, customer:, integration_customer:, credit_note:)
              super(integration:, billing_entity: customer.billing_entity)

              @customer = customer
              @integration_customer = integration_customer
              @credit_note = credit_note
              @billing_entity = customer.billing_entity
            end

            def body
              shipping = customer.effective_shipping_address
              items = credit_note.items.order(created_at: :asc)
              @subtotals = ::CreditNotes::WalletCreditAmounts.subtotals_by_item(credit_note, items:) if credit_note.before_tax_wallet?

              [
                {
                  "id" => "cn_#{credit_note.id}",
                  "type" => "returnInvoice",
                  "issuing_date" => credit_note.issuing_date,
                  "currency" => credit_note.currency,
                  "contact" => {
                    "external_id" => integration_customer&.external_customer_id,
                    "name" => customer.name,
                    "address_line_1" => shipping[:address_line1],
                    "city" => shipping[:city],
                    "zip" => shipping[:zipcode],
                    "region" => shipping[:state],
                    "country" => shipping[:country],
                    "taxable" => customer.tax_identification_number.present?,
                    "tax_number" => customer.tax_identification_number
                  },
                  "billing_entity" => {
                    "address_line_1" => billing_entity&.address_line1,
                    "city" => billing_entity&.city,
                    "zip" => billing_entity&.zipcode,
                    "region" => billing_entity&.state,
                    "country" => billing_entity&.country
                  },
                  "fees" => items.map { |item| cn_item(item) }
                }
              ]
            end

            def cn_item(item)
              fee = item.fee

              {
                "item_id" => fee.item_id,
                "item_code" => mapped_item(fee)&.external_id,
                "unit" => fee.units,
                "amount" => item_amount(item, fee)
              }
            end

            private

            attr_reader :customer, :integration_customer, :credit_note, :billing_entity

            def item_amount(item, fee)
              subtotal = @subtotals ? @subtotals.fetch(item) : item.sub_total_excluding_taxes_amount_cents
              amount = (subtotal.round * -1).fdiv(fee.amount.currency.subunit_to_unit)

              amount.to_s
            end
          end
        end
      end
    end
  end
end
