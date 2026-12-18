# frozen_string_literal: true

module Integrations
  module Aggregator
    module CreditNotes
      module Payloads
        class Quickbooks < BasePayload
          include Integrations::Aggregator::QuickbooksAmounts

          TAXABLE_LINE_CODE = "TAX"

          # The input of the Nango quickbooks-create-credit-memo action for the credit and the offset, which creates
          # the credit memo with its tax in one call. requestId makes the create idempotent on the provider side.
          def body
            check_credit_note!

            sales_document(credit_memo_lines, credit_memo_tax_cents).merge(
              "privateNote" => private_note,
              "requestId" => credit_note.id
            )
          end

          # The input of the Nango quickbooks-create-refund-receipt action for the refund: money paid back from the
          # refund account, with no open credit left on the customer.
          def refund_receipt_body
            check_credit_note!
            raise failure("refund_account_missing") unless refund_account

            sales_document(refund_lines, refund_tax_cents).merge(
              "privateNote" => refund_private_note,
              "requestId" => "#{credit_note.id}-refund",
              "depositToAccountRef" => {"value" => refund_account.external_id}
            )
          end

          # Marks a QuickBooks credit memo as the one of this Lago credit note.
          def private_note
            "Lago Credit Note: #{credit_note.id}"
          end

          def refund_private_note
            "Lago Credit Note Refund: #{credit_note.id}"
          end

          def integration_refund_receipt
            @integration_refund_receipt ||=
              IntegrationResource.find_by(integration:, syncable: credit_note, resource_type: "refund_receipt")
          end

          # The input of Nango's create-payment action for the offset: the credit memo applied to the original invoice.
          def offset_payment_body(credit_memo_id:, invoice_id:)
            quickbooks_credit_application(
              customer_id: integration_customer.external_customer_id,
              txn_date:,
              private_note: offset_private_note,
              amount: money(credit_note.offset_amount_cents),
              invoice_id:,
              credit_memo_id:
            )
          end

          def offset_private_note
            "Lago Credit Note Offset: #{credit_note.id}"
          end

          def txn_date
            credit_note.issuing_date.strftime("%Y-%m-%d")
          end

          private

          # QuickBooks caps DocNumber at 21 characters, and a credit note number is its invoice number plus
          # "-CN001". A longer number is left out, so QuickBooks numbers the document, and the customer memo carries
          # the Lago number on every document for reconciliation.
          def sales_document(document_lines, tax_cents)
            {
              "customerRef" => {"value" => integration_customer.external_customer_id},
              "txnDate" => txn_date,
              "docNumber" => (credit_note.number unless document_number_too_long?(credit_note.number)),
              "customerMemo" => {"value" => "Credit note #{credit_note.number}"},
              "currencyRef" => {"value" => credit_note.currency},
              "line" => document_lines.map do |line|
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
                "totalTax" => money(tax_cents)
              }
            }.compact
          end

          # The refund receipt gets the refund's share of the tax and of every line, the credit memo the rest, so
          # each document's lines plus tax equal its amount and the two add up to the credit note.
          def refund_tax_cents
            @refund_tax_cents ||=
              (BigDecimal(credit_note.taxes_amount_cents) * credit_note.refund_amount_cents / credit_note.total_amount_cents).round
          end

          def credit_memo_tax_cents
            credit_note.taxes_amount_cents - refund_tax_cents
          end

          def refund_lines
            @refund_lines ||= begin
              subtotal_cents = lines.sum { |line| line["amount_cents"] }
              refund_subtotal_cents = credit_note.refund_amount_cents - refund_tax_cents
              raise failure("amount_mismatch") if subtotal_cents.zero? && !refund_subtotal_cents.zero?

              precise_lines = lines.map do |line|
                share = subtotal_cents.zero? ? 0 : BigDecimal(line["amount_cents"]) * refund_subtotal_cents / subtotal_cents
                line.merge("precise_amount_cents" => BigDecimal(share.to_s))
              end
              round_to(precise_lines, refund_subtotal_cents)
            end
          end

          def credit_memo_lines
            lines.zip(refund_lines).map do |line, refund_line|
              line.merge("amount_cents" => line["amount_cents"] - refund_line["amount_cents"])
            end
          end

          # The refund account mapping, or the payment deposit account when none is mapped, so an integration that
          # only maps the deposit account keeps syncing refunds. A billing entity's mappings come before the
          # organization's, as each billing entity can bank elsewhere. The fallback item is an Item, never an account.
          def refund_account
            @refund_account ||= integration.integration_collection_mappings
              .select { |mapping| (mapping.refund_account? || mapping.account?) && [billing_entity&.id, nil].include?(mapping.billing_entity_id) }
              .min_by { |mapping| [mapping.billing_entity_id ? 0 : 1, mapping.refund_account? ? 0 : 1] }
          end

          # Refuses the credit note before anything is sent, in the order of the invoice payload: currency, mappings,
          # tax code, then amounts.
          def check_credit_note!
            raise failure("unsupported_currency") unless supported_currency?(currency)

            built_lines = lines
            tax_code_error = tax_mapping.tax_code_error
            raise failure(tax_code_error) if tax_code_error

            if built_lines.sum { |line| line["amount_cents"] } + credit_note.taxes_amount_cents != credit_note.total_amount_cents
              raise failure("amount_mismatch")
            end
          end

          def lines
            @lines ||= begin
              items = credit_note.items.reload.sort_by { |item| [item.created_at, item.id] }
              subtotal = credit_note.sub_total_excluding_taxes_amount_cents
              if subtotal == credit_note.precise_sub_total_excluding_taxes_amount_cents.round
                precise_lines = items.map { |item| item_line(item) }
                precise_lines << coupon_line if credit_note.precise_coupons_adjustment_amount_cents.positive?
                round_to(precise_lines, subtotal)
              else
                allocated_lines(items, subtotal)
              end
            end
          end

          # Earlier credits can leave more than one cent of rounding on a single line.
          def allocated_lines(items, subtotal)
            discount = credit_note.coupons_adjustment_amount_cents
            amounts = Taxes::Allocation.by_group(subtotal + discount, items.map { |item| [item] })
            lines = items.zip(amounts).map do |item, amount|
              item_line(item).except("precise_amount_cents").merge("amount_cents" => amount)
            end
            lines << coupon_line.except("precise_amount_cents").merge("amount_cents" => -discount) if discount.positive?
            lines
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
        end
      end
    end
  end
end
