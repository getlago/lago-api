# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      module CreditNotes
        module Payloads
          class Avalara < Base
            def body
              shipping = customer.effective_shipping_address
              items = ordered_items
              amounts = line_amounts(items.map { [it] })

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
                  "fees" => items.zip(amounts).map { |item, amount| cn_item(item, amount) }
                }
              ]
            end

            private

            def cn_item(item, amount)
              fee = item.fee

              {
                "item_id" => fee.item_id,
                "item_code" => mapped_item(fee)&.external_id,
                "unit" => fee.units,
                "amount" => (-amount.to_d / fee.amount.currency.subunit_to_unit).to_s("F")
              }
            end
          end
        end
      end
    end
  end
end
