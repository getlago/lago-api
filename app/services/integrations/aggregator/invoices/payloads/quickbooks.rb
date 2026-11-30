# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      module Payloads
        class Quickbooks < BasePayload
          # When true, credit notes are sent as a negative line on the credit_note mapping
          # and the expected total is the invoice total. When false, they are left out of the lines
          # and the expected total is the invoice total before credit notes.
          CREDIT_NOTE_LINE = false
          MAX_CURRENCY_DECIMALS = 2
          MAX_DOCUMENT_NUMBER_LENGTH = 21

          def body
            check_invoice!

            {
              "lago_id" => invoice.id,
              "number" => invoice.number,
              "issuing_date" => invoice.issuing_date.strftime("%Y-%m-%d"),
              "payment_due_date" => invoice.payment_due_date.strftime("%Y-%m-%d"),
              "currency" => invoice.currency,
              "currency_decimals" => currency_decimals,
              "external_contact_id" => integration_customer.external_customer_id,
              "reference" => invoice.purchase_order_number,
              "lines" => lines,
              "tax" => {
                "tax_code_id" => tax_mapping.external_id,
                "amount_cents" => invoice.taxes_amount_cents
              },
              "credit_note_credits_amount_cents" => invoice.credit_notes_amount_cents,
              "expected_total_amount_cents" => expected_total_amount_cents
            }
          end

          private

          # Refuses the invoice before anything is sent, in this order: currency, number, mappings,
          # tax code, then amounts.
          def check_invoice!
            raise failure("unsupported_currency") unless supported_currency?
            raise failure("document_number_too_long") if invoice.number.length > MAX_DOCUMENT_NUMBER_LENGTH

            built_lines = lines
            tax_code_error = tax_mapping.tax_code_error
            raise failure(tax_code_error) if tax_code_error

            if built_lines.sum { |line| line["amount_cents"] } + invoice.taxes_amount_cents != expected_total_amount_cents
              raise failure("amount_mismatch")
            end
          end

          # The amounts are sent as integer cents with currency_decimals, so the subunit must be a power of ten.
          def supported_currency?
            currency.exponent <= MAX_CURRENCY_DECIMALS && currency.subunit_to_unit == 10**currency.exponent
          end

          # QuickBooks accepts zero-amount lines, so the zero-amount fee filter of BasePayload is bypassed.
          def fees
            @fees ||= invoice.fees.order(created_at: :asc)
          end

          def lines
            @lines ||= fee_lines + credit_lines
          end

          def tax_mapping
            @tax_mapping ||= tax_item || raise(invalid_mapping_failure)
          end

          def expected_total_amount_cents
            if CREDIT_NOTE_LINE
              invoice.total_amount_cents
            else
              invoice.total_amount_cents + invoice.credit_notes_amount_cents
            end
          end

          def currency
            @currency ||= Money::Currency.new(invoice.currency)
          end

          def currency_decimals
            currency.exponent
          end

          def fee_lines
            fees.map { |fee| fee_line(fee) }
          end

          # Amount is always the fee amount. Quantity and unit price are the fee units and the amount per unit
          # when that amount is a whole number of cents, otherwise one unit at the fee amount.
          def fee_line(fee)
            mapped_item = item(fee)
            description = "#{mapped_item["description"]}#{fee.grouped_by_display}"
            amount_cents = BigDecimal(fee.amount_cents)
            units = BigDecimal(fee.units.to_s)

            if units.positive? && (amount_cents % units).zero?
              quantity = decimal_string(units)
              unit_amount_cents = (amount_cents / units).to_i
            else
              quantity = "1"
              unit_amount_cents = fee.amount_cents
              description = "#{description} (#{decimal_string(units)} units at #{decimal_string(fee.precise_unit_amount)} each)"
            end

            {
              "kind" => "fee",
              "item_id" => mapped_item["external_id"],
              "description" => description,
              "quantity" => quantity,
              "unit_amount_cents" => unit_amount_cents,
              "amount_cents" => fee.amount_cents,
              "taxable" => true
            }
          end

          def credit_lines
            credits = [
              credit_line("progressive_billing_credit", "Usage already billed", invoice.progressive_billing_credit_amount_cents) { credit_item },
              credit_line("coupon", "Coupons", invoice.coupons_amount_cents) { coupon_item },
              credit_line("prepaid_credit", "Prepaid credit", invoice.prepaid_credit_amount_cents) { credit_item }
            ]

            if CREDIT_NOTE_LINE
              credits << credit_line("credit_note", "Credit note", invoice.credit_notes_amount_cents) { credit_note_item }
            end

            credits.compact
          end

          def credit_line(kind, description, amount_cents)
            return unless amount_cents.positive?

            mapping = yield
            unless mapping
              raise invalid_mapping_failure
            end

            {
              "kind" => kind,
              "item_id" => mapping.external_id,
              "description" => description,
              "quantity" => "1",
              "unit_amount_cents" => -amount_cents,
              "amount_cents" => -amount_cents,
              "taxable" => true
            }
          end

          # Plain decimal notation without a trailing ".0": "1500", "0.5", never "0.15e4".
          def decimal_string(value)
            BigDecimal(value.to_s).to_s("F").delete_suffix(".0")
          end

          def invalid_mapping_failure
            failure("invalid_mapping")
          end

          def failure(code)
            Integrations::Aggregator::BasePayload::Failure.new(nil, code:)
          end
        end
      end
    end
  end
end
