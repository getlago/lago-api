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
            tax_type = line_tax_type
            if tax_type
              item["tax_type"] = tax_type
            end
            item
          end

          def coupons
            coupons = super
            tax_type = line_tax_type
            coupons.each do |coupon|
              coupon["item_code"] = coupon.delete("external_id")
              if tax_type
                coupon["tax_type"] = tax_type
              end
            end
          end
        end
      end
    end
  end
end
