# frozen_string_literal: true

module Integrations
  module Aggregator
    module Taxes
      TaxResult = Data.define(
        :item_key,
        :item_id,
        :item_code,
        :amount_cents,
        :tax_amount_cents,
        :tax_breakdown
      ) do
        def self.index_first_by(fees, key:)
          fees.each_with_object({}) do |item, index|
            lookup_key = item.public_send(key)
            # A JSON number may come back as a float but still needs to match an integer fee key.
            lookup_key = lookup_key.to_i if lookup_key.is_a?(Float) && lookup_key.finite? && lookup_key == lookup_key.to_i
            index[lookup_key] ||= item
          end
        end

        # Preserve allocations made for a grouped charge; otherwise reconcile the
        # provider's line total with its jurisdiction breakdown.
        def allocated_amounts
          if tax_breakdown.all? { |tax| !tax.allocated_amount_cents.nil? }
            tax_breakdown.map(&:allocated_amount_cents)
          else
            weights = tax_breakdown.map { |tax| tax.tax_amount || 0 }
            Allocation.call(tax_amount_cents || weights.sum, weights)
          end
        end
      end

      TaxResult::TaxBreakdownItem = Data.define(
        :name,
        :rate,
        :tax_amount,
        :type,
        :allocated_amount_cents
      ) do
        def initialize(allocated_amount_cents: nil, **) = super

        def tax_code = name.parameterize(separator: "_")

        # The rate is left out: the services that apply taxes convert it themselves.
        def applied_tax_attributes
          {
            tax_description: type,
            tax_code:,
            tax_name: name
          }
        end
      end
    end
  end
end
