# frozen_string_literal: true

module Fees
  class AmountsService
    Prepaid = Data.define(:priced, :prepaid, :units) do
      def apply
        priced.amount = [priced.amount - prepaid.amount, 0.to_d].max
        priced.unit_amount = units.zero? ? 0.to_d : priced.amount / units
        priced.amount_details = if priced.amount_details.key?(:graduated_ranges)
          {graduated_ranges: additional_tiers(priced.amount_details.fetch(:graduated_ranges), prepaid.amount_details.fetch(:graduated_ranges))}
        else
          {}
        end
        priced
      end

      private

      def additional_tiers(tiers, prepaid_tiers)
        tiers.zip(prepaid_tiers).filter_map do |tier, prepaid|
          next tier unless prepaid

          extra_units = tier.fetch(:units).to_d - prepaid.fetch(:units).to_d
          next unless extra_units.positive?

          # The flat fee was already paid when the customer first reached this tier.
          extra_amount = tier.fetch(:per_unit_total_amount) - prepaid.fetch(:per_unit_total_amount)
          tier.merge(units: extra_units.to_s, flat_unit_amount: 0.to_d,
            per_unit_total_amount: extra_amount, total_with_flat_amount: extra_amount)
        end
      end
    end
  end
end
