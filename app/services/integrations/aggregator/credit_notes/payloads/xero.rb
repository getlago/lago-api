# frozen_string_literal: true

module Integrations
  module Aggregator
    module CreditNotes
      module Payloads
        class Xero < BasePayload
          include XeroTaxType

          def body
            super.map do |credit_note_payload|
              credit_note_payload.merge("fees" => with_taxes_in_hundredths(credit_note_payload["fees"], resource: credit_note))
            end
          end

          private

          def item(credit_note_item)
            item = super
            item["item_code"] = item.delete("external_id")
            with_tax_type(item)
          end

          def coupons
            super.each do |coupon|
              coupon["item_code"] = coupon.delete("external_id")
              with_tax_type(coupon)
            end
          end

          def taxed_fees
            credit_note.items.includes(fee: :applied_taxes).reject { |item| item.amount_cents.zero? }.map(&:fee)
          end
        end
      end
    end
  end
end
