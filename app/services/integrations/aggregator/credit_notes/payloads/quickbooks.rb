# frozen_string_literal: true

module Integrations
  module Aggregator
    module CreditNotes
      module Payloads
        class Quickbooks < BasePayload
          include Integrations::Aggregator::QuickbooksAmounts

          MAX_CURRENCY_DECIMALS = 2
          MAX_DOCUMENT_NUMBER_LENGTH = 21
          TAXABLE_LINE_CODE = "TAX"

          # The input of the Nango quickbooks-create-credit-memo action, which creates the credit memo with its tax
          # in one call. requestId makes the create idempotent on the provider side, keyed on the Lago credit note id.
          def body
            check_credit_note!

            {
              "customerRef" => {"value" => integration_customer.external_customer_id},
              "txnDate" => txn_date,
              "docNumber" => credit_note.number,
              "currencyRef" => {"value" => credit_note.currency},
              "privateNote" => private_note,
              "requestId" => credit_note.id,
              "line" => lines.map do |line|
                {
                  "detailType" => "SalesItemLineDetail",
                  "amount" => money(line["amount_cents"]),
                  "description" => line["description"],
                  "salesItemLineDetail" => {
                    "itemRef" => {"value" => line["item_id"]},
                    "qty" => 1,
                    "unitPrice" => money(line["amount_cents"]),
                    "taxCodeRef" => {"value" => TAXABLE_LINE_CODE}
                  }
                }
              end,
              "txnTaxDetail" => {
                "txnTaxCodeRef" => {"value" => tax_mapping.external_id},
                "totalTax" => money(credit_note.taxes_amount_cents)
              }
            }
          end

          # Marks a QuickBooks credit memo as the one of this Lago credit note.
          def private_note
            "Lago Credit Note: #{credit_note.id}"
          end

          # The input of Nango's create-payment action for the offset: a zero-amount payment that applies the
          # credit memo to the original invoice, QuickBooks' own way to use a credit.
          def offset_payment_body(credit_memo_id:, invoice_id:)
            amount = money(credit_note.offset_amount_cents)

            {
              "CustomerRef" => {"value" => integration_customer.external_customer_id},
              "TotalAmt" => 0,
              "TxnDate" => txn_date,
              "PrivateNote" => offset_private_note,
              "Line" => [
                {"Amount" => amount, "LinkedTxn" => [{"TxnId" => invoice_id, "TxnType" => "Invoice"}]},
                {"Amount" => amount, "LinkedTxn" => [{"TxnId" => credit_memo_id, "TxnType" => "CreditMemo"}]}
              ]
            }
          end

          def offset_private_note
            "Lago Credit Note Offset: #{credit_note.id}"
          end

          def txn_date
            credit_note.issuing_date.strftime("%Y-%m-%d")
          end

          private

          # Refuses the credit note before anything is sent, in the order of the invoice payload: currency, number,
          # mappings, tax code, then amounts.
          def check_credit_note!
            # Refunds become QuickBooks refund receipts, not credit memos. Until then nothing is sent for them.
            raise failure("refund_not_supported") if credit_note.refund_amount_cents.positive?
            raise failure("unsupported_currency") unless supported_currency?
            raise failure("document_number_too_long") if credit_note.number.length > MAX_DOCUMENT_NUMBER_LENGTH

            built_lines = lines
            tax_code_error = tax_mapping.tax_code_error
            raise failure(tax_code_error) if tax_code_error

            if built_lines.sum { |line| line["amount_cents"] } + credit_note.taxes_amount_cents != credit_note.total_amount_cents
              raise failure("amount_mismatch")
            end
          end

          def supported_currency?
            currency.exponent <= MAX_CURRENCY_DECIMALS && currency.subunit_to_unit == 10**currency.exponent
          end

          # Lago rounds the subtotal once from precise amounts (CreditNote#sub_total_excluding_taxes_amount_cents),
          # so the item and coupon amounts rounded one by one can miss it by a cent. Each line is rounded from its
          # precise amount so the lines add up to that subtotal.
          def lines
            @lines ||= begin
              precise_lines = credit_note.items.order(created_at: :asc).map { |credit_note_item| item_line(credit_note_item) }
              precise_lines << coupon_line if credit_note.precise_coupons_adjustment_amount_cents.positive?

              round_to(precise_lines, precise_lines.sum { |line| line["precise_amount_cents"] }.round)
            end
          end

          def item_line(credit_note_item)
            mapped_item = item(credit_note_item)

            {
              "item_id" => mapped_item["external_id"],
              "description" => mapped_item["description"],
              "precise_amount_cents" => BigDecimal(credit_note_item.precise_amount_cents.to_s)
            }
          end

          def coupon_line
            raise failure("invalid_mapping") unless coupon_item

            {
              "item_id" => coupon_item.external_id,
              "description" => "Coupons",
              "precise_amount_cents" => -BigDecimal(credit_note.precise_coupons_adjustment_amount_cents.to_s)
            }
          end

          # Largest remainder: every line is floored, then the cents still missing from the total go one each to
          # the lines with the largest remainders. A line never moves more than one cent from its precise amount.
          def round_to(precise_lines, total_cents)
            floored = precise_lines.map { |line| line["precise_amount_cents"].floor }
            missing = total_cents - floored.sum
            raise failure("amount_mismatch") unless missing.between?(0, precise_lines.size)

            rounded_up = precise_lines.each_index
              .sort_by { |index| [-(precise_lines[index]["precise_amount_cents"] - floored[index]), index] }
              .first(missing)

            precise_lines.each_with_index.map do |line, index|
              line.except("precise_amount_cents").merge(
                "amount_cents" => floored[index] + (rounded_up.include?(index) ? 1 : 0)
              )
            end
          end

          def tax_mapping
            @tax_mapping ||= tax_item || raise(failure("invalid_mapping"))
          end

          def currency
            @currency ||= Money::Currency.new(credit_note.currency)
          end

          def money(amount_cents)
            quickbooks_amount(amount_cents, currency)
          end

          def failure(code)
            Integrations::Aggregator::BasePayload::Failure.new(nil, code:)
          end
        end
      end
    end
  end
end
