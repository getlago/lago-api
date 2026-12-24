# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      module Payloads
        class Quickbooks < BasePayload
          include Integrations::Aggregator::QuickbooksAmounts

          TAXABLE_LINE_CODE = "TAX"
          NON_TAXABLE_LINE_CODE = "NON"

          # A credit note's own sync runs once, when it is created, and retries for about 4 hours (10 polynomial
          # attempts of Integrations::Aggregator::CreditNotes::CreateJob). Past this wait, a memo still missing
          # failed for good and is not waited for.
          CREDIT_MEMO_WAIT = 4.hours

          # The input of the Nango quickbooks-create-invoice action, which creates the invoice with its tax in one
          # call: every line with its tax flag, the invoice tax on the tax mapping and the Lago marker.
          # requestId lets the action make the create idempotent on the provider side, keyed on the Lago invoice id.
          def body
            check_invoice!

            {
              **document_reference,
              "dueDate" => due_date,
              "customerMemo" => {"value" => "Invoice #{invoice.number}"},
              "currencyRef" => {"value" => invoice.currency},
              "privateNote" => private_note,
              "requestId" => invoice.id,
              "line" => lines.map do |line|
                {
                  "detailType" => "SalesItemLineDetail",
                  "amount" => money(line["amount_cents"]),
                  "description" => line["description"],
                  "salesItemLineDetail" => {
                    "itemRef" => {"value" => line["item_id"]},
                    "qty" => line["quantity"],
                    "unitPrice" => money(line["unit_amount_cents"]),
                    "taxCodeRef" => {"value" => line["tax_code"]}
                  }
                }
              end,
              "txnTaxDetail" => {
                "txnTaxCodeRef" => {"value" => tax_mapping.external_id},
                "totalTax" => money(invoice.taxes_amount_cents)
              }
            }
          end

          # The fields the invoice is looked up by.
          def document_reference
            {
              "customerRef" => {"value" => integration_customer.external_customer_id},
              "txnDate" => txn_date,
              "docNumber" => document_number
            }.compact
          end

          # Marks a QuickBooks invoice as the one of this Lago invoice.
          def private_note
            "Lago Invoice: #{invoice.id}"
          end

          # The credit note credits this invoice uses, each with the id of its credit memo. They are applied to the
          # QuickBooks invoice from their memos instead of a "Credit notes" line, so QuickBooks reduces the books
          # once. A nil id is a memo still expected from the credit note's own sync. A credit whose memo is neither
          # synced nor expected stays on the "Credit notes" line.
          def credits_to_apply
            @credits_to_apply ||= credit_note_credits.filter_map do |credit|
              credit_memo_id = IntegrationResource
                .find_by(integration:, syncable: credit.credit_note, resource_type: "credit_note")&.external_id
              [credit, credit_memo_id] if credit_memo_id || credit_memo_expected?(credit.credit_note)
            end
          end

          def credit_memos_pending?
            credits_to_apply.any? { |_credit, credit_memo_id| credit_memo_id.nil? }
          end

          # The input of Nango's create-payment action applying one credit to the invoice from its credit memo.
          def credit_application_body(credit:, invoice_id:, credit_memo_id:)
            quickbooks_credit_application(
              customer_id: integration_customer.external_customer_id,
              txn_date:,
              private_note: "Lago Credit Applied: #{credit.id}",
              amount: money(credit.amount_cents),
              invoice_id:,
              credit_memo_id:
            )
          end

          private

          # QuickBooks caps DocNumber at 21 characters. A longer number is sent without its dashes, and left out when it
          # is still too long. The customer memo carries the exact Lago number on every invoice.
          def document_number
            [invoice.number, invoice.number.delete("-")].find { |number| !document_number_too_long?(number) }
          end

          # Refuses the invoice before anything is sent, in this order: currency, mappings, tax code,
          # then amounts.
          def check_invoice!
            raise failure("unsupported_currency") unless supported_currency?(currency)

            built_lines = lines
            tax_code_error = tax_mapping.tax_code_error
            raise failure(tax_code_error) if tax_code_error

            # The credits applied from credit memos come after the invoice is created, so it is sent before them.
            expected_cents = invoice.total_amount_cents + applied_credit_cents
            if built_lines.sum { |line| line["amount_cents"] } + invoice.taxes_amount_cents != expected_cents
              raise failure("amount_mismatch")
            end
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

          def currency
            @currency ||= Money::Currency.new(invoice.currency)
          end

          def txn_date
            invoice.issuing_date.strftime("%Y-%m-%d")
          end

          def due_date
            invoice.payment_due_date.strftime("%Y-%m-%d")
          end

          def money(amount_cents)
            quickbooks_amount(amount_cents, currency)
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
              quantity = json_number(units)
              unit_amount_cents = (amount_cents / units).to_i
            else
              quantity = 1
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

          # Usage already billed and coupons come off before tax, so they stay taxable. Prepaid credits come off
          # after tax and are not taxable sales. Credit note credits are applied from their credit memos instead.
          def credit_note_credits
            @credit_note_credits ||= invoice.credits.credit_note_kind.includes(:credit_note).order(:created_at).to_a
          end

          # A memo comes only from a sync that ran when the credit note was created, with the customer already
          # linked to QuickBooks and credit note sync on, and that is still retrying. A credit note whose credit is
          # already on the line of a QuickBooks invoice never gets a memo.
          def credit_memo_expected?(credit_note)
            integration.sync_credit_notes &&
              credit_note.created_at >= integration_customer.created_at &&
              credit_note.created_at > CREDIT_MEMO_WAIT.ago &&
              !credit_used_on_quickbooks_invoice?(credit_note)
          end

          def applied_credit_cents
            credits_to_apply.sum { |credit, _credit_memo_id| credit.amount_cents }
          end

          def credit_note_line_cents
            invoice.credit_notes_amount_cents - applied_credit_cents
          end

          def credit_lines
            [
              credit_line("progressive_billing_credit", "Usage already billed", invoice.progressive_billing_credit_amount_cents, TAXABLE_LINE_CODE) { credit_item },
              credit_line("coupon", "Coupons", invoice.coupons_amount_cents, TAXABLE_LINE_CODE) { coupon_item },
              credit_line("prepaid_credit", "Prepaid credit", invoice.prepaid_credit_amount_cents, NON_TAXABLE_LINE_CODE) { credit_item },
              credit_line("credit_note", "Credit notes", credit_note_line_cents, NON_TAXABLE_LINE_CODE) { credit_note_item }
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
              "quantity" => 1,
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
        end
      end
    end
  end
end
