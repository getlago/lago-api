# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      class BasePayload < Integrations::Aggregator::BasePayload
        private

        # Rounds the lines together so they add up to their rounded sum, each within a cent of its subtotal.
        def round_line_amounts(lines)
          rounded = Allocation.round_preserving_sum(lines.map(&:sub_total_excluding_taxes_amount_cents))
          # Two draft fees of the same add-on are equal, so the hash compares by identity before it is filled.
          lines.zip(rounded).each_with_object({}.compare_by_identity) { |(line, amount), amounts| amounts[line] = amount }
        end

        def mapped_item(fee)
          if fee.product?
            product_item(fee)
          elsif fee.credit_purchase?
            credit_item
          elsif fee.charge?
            billable_metric_item(fee)
          elsif fee.add_on_id.present?
            add_on_item(fee)
          elsif fee.fixed_charge?
            fixed_charge_item(fee)
          elsif fee.commitment?
            commitment_item
          elsif fee.subscription?
            subscription_item
          end
        end
      end
    end
  end
end
