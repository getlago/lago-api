# frozen_string_literal: true

module Integrations
  module Aggregator
    module CreditNotes
      module Payloads
        class Xero < BasePayload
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
        end
      end
    end
  end
end
