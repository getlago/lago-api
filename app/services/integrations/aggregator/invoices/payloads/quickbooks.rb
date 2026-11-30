# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      module Payloads
        class Quickbooks < BasePayload
          MAX_CURRENCY_DECIMALS = 2
          MAX_DOCUMENT_NUMBER_LENGTH = 21
          TAXABLE_LINE_CODE = "TAX"
          NON_TAXABLE_LINE_CODE = "NON"
          PRE_TAX_LINE_KINDS = %w[fee coupon progressive_billing_credit].freeze

          # The input of the Nango create-invoice action. It keeps the customer, dates, number, currency and the
          # pre-tax lines, and drops the tax fields: create-invoice sends no tax, so the after-tax credits could
          # take its total below zero. The full invoice is sent right after with update_body.
          def create_body
            check_invoice!

            {
              "customerRef" => {"value" => integration_customer.external_customer_id},
              "txnDate" => txn_date,
              "dueDate" => due_date,
              "docNumber" => invoice.number,
              "currencyRef" => {"value" => invoice.currency},
              "line" => pre_tax_lines.map do |line|
                {
                  "detailType" => "SalesItemLineDetail",
                  "amount" => money(line["amount_cents"]),
                  "description" => line["description"],
                  "salesItemLineDetail" => {
                    "itemRef" => {"value" => line["item_id"]},
                    "qty" => line["quantity"],
                    "unitPrice" => money(line["unit_amount_cents"])
                  }
                }
              end
            }
          end

          # The full QuickBooks invoice sent to the Nango update-invoice action. QuickBooks replaces the invoice with
          # it, so it carries every field: the tax flag of each line, the invoice tax on the tax mapping and the
          # Lago marker.
          def update_body(id:, sync_token:)
            check_invoice!

            {
              "Id" => id,
              "SyncToken" => sync_token,
              "CustomerRef" => {"value" => integration_customer.external_customer_id},
              "DocNumber" => invoice.number,
              "TxnDate" => txn_date,
              "DueDate" => due_date,
              "CurrencyRef" => {"value" => invoice.currency},
              "PrivateNote" => private_note,
              "Line" => lines.map do |line|
                {
                  "DetailType" => "SalesItemLineDetail",
                  "Amount" => money(line["amount_cents"]),
                  "Description" => line["description"],
                  "SalesItemLineDetail" => {
                    "ItemRef" => {"value" => line["item_id"]},
                    "Qty" => line["quantity"],
                    "UnitPrice" => money(line["unit_amount_cents"]),
                    "TaxCodeRef" => {"value" => line["tax_code"]}
                  }
                }
              end,
              "TxnTaxDetail" => {
                "TxnTaxCodeRef" => {"value" => tax_mapping.external_id},
                "TotalTax" => money(invoice.taxes_amount_cents)
              }
            }
          end

          # Marks a QuickBooks invoice as the one of this Lago invoice.
          def private_note
            "Lago Invoice: #{invoice.id}"
          end

          # The sum of the pre-tax lines in currency units, which is the TotalAmt of the invoice create-invoice leaves.
          def pre_tax_total
            BigDecimal(pre_tax_lines.sum { |line| line["amount_cents"] }) / currency.subunit_to_unit
          end

          # Whether a QuickBooks invoice without a note is the one create-invoice left for this Lago invoice before
          # an update that did not succeed: same customer, same date and the total of the pre-tax lines.
          def created_invoice?(record)
            record["PrivateNote"].blank? &&
              record.dig("CustomerRef", "value").to_s == integration_customer.external_customer_id &&
              record["TxnDate"].to_s == txn_date &&
              BigDecimal(record["TotalAmt"].to_s, exception: false) == pre_tax_total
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

            if built_lines.sum { |line| line["amount_cents"] } + invoice.taxes_amount_cents != invoice.total_amount_cents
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

          # Fees, coupons and usage already billed: the lines that come off before tax.
          def pre_tax_lines
            lines.select { |line| PRE_TAX_LINE_KINDS.include?(line["kind"]) }
          end

          def tax_mapping
            @tax_mapping ||= tax_item || raise(invalid_mapping_failure)
          end

          def currency
            @currency ||= Money::Currency.new(invoice.currency)
          end

          def currency_decimals
            currency.exponent
          end

          def txn_date
            invoice.issuing_date.strftime("%Y-%m-%d")
          end

          def due_date
            invoice.payment_due_date.strftime("%Y-%m-%d")
          end

          # Integer cents as a decimal string with currency_decimals digits, never through a Float: 10007 is "100.07".
          def money(amount_cents)
            units, subunits = amount_cents.abs.divmod(currency.subunit_to_unit)
            sign = amount_cents.negative? ? "-" : ""
            return "#{sign}#{units}" if currency_decimals.zero?

            "#{sign}#{units}.#{subunits.to_s.rjust(currency_decimals, "0")}"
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
              "tax_code" => TAXABLE_LINE_CODE
            }
          end

          # Usage already billed and coupons come off before tax, so they stay taxable. Prepaid credits and
          # credit notes come off after tax and are not taxable sales.
          def credit_lines
            [
              credit_line("progressive_billing_credit", "Usage already billed", invoice.progressive_billing_credit_amount_cents, TAXABLE_LINE_CODE) { credit_item },
              credit_line("coupon", "Coupons", invoice.coupons_amount_cents, TAXABLE_LINE_CODE) { coupon_item },
              credit_line("prepaid_credit", "Prepaid credit", invoice.prepaid_credit_amount_cents, NON_TAXABLE_LINE_CODE) { credit_item },
              credit_line("credit_note", "Credit notes", invoice.credit_notes_amount_cents, NON_TAXABLE_LINE_CODE) { credit_note_item }
            ].compact
          end

          def credit_line(kind, description, amount_cents, tax_code)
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
              "tax_code" => tax_code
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
