# frozen_string_literal: true

module Integrations
  module Aggregator
    # Amounts as QuickBooks takes them, shared by the invoice and payment payloads so a payment line matches the
    # invoice balance it pays.
    module QuickbooksAmounts
      # Integer cents as a JSON number in currency units, divided as a BigDecimal: 10007 is 100.07, 10000 is 100.
      def quickbooks_amount(amount_cents, currency)
        json_number(BigDecimal(amount_cents) / currency.subunit_to_unit)
      end

      # An Integer when whole, otherwise the Float that prints as the same decimal, since a BigDecimal is
      # serialized as a JSON string.
      def json_number(value)
        value.frac.zero? ? value.to_i : value.to_f
      end
    end
  end
end
