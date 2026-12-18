# frozen_string_literal: true

module EInvoices
  module CreditNotes
    module Common
      def notes
        [
          "Credit Note ID: #{credit_note.id}",
          "Original Invoice: #{credit_note.invoice.number}",
          "Reason: #{credit_note.reason}"
        ]
      end

      def credits_and_payments(&block)
        yield EInvoices::BaseSerializer::STANDARD_PAYMENT, credit_note.credit_amount
      end

      def taxes(&block)
        grouped_items = amounts.lines.keys.group_by { |item| item.fee.taxes_rate }
        booked = void_taxes_by_rate(grouped_items.keys)
        # A previous note can exhaust a fee but leave a cent at its tax rate.
        booked&.each { |rate, cents| grouped_items[rate] ||= [] if cents.positive? }
        grouped_items = grouped_items.sort.to_h
        discounts = allowances_per_tax_rate
        basis_amounts = grouped_items.map do |tax_rate, items|
          items.sum { |item| amounts.lines.fetch(item) } - discounts.fetch(tax_rate, 0)
        end
        booked_amounts = if booked
          grouped_items.keys.map { |rate| booked.fetch(rate, 0) }
        elsif credit_note.invoice.provider_taxes?
          Integrations::Aggregator::Taxes::Allocation.by_group(
            credit_note.taxes_amount_cents, grouped_items.values,
            amount: ->(item) { prorated_tax_amount(item, :taxes_amount_cents) },
            precise_amount: ->(item) { prorated_tax_amount(item, :taxes_precise_amount_cents) }
          )
        else
          precise_amounts = grouped_items.keys.zip(basis_amounts).map { |rate, basis| basis * rate.to_d / 100 }
          Integrations::Aggregator::Taxes::Allocation.call(credit_note.taxes_amount_cents, precise_amounts)
        end

        grouped_items.each_with_index do |(tax_rate, items), index|
          tax_category = tax_category_code(type: items.first&.fee&.fee_type, tax_rate: tax_rate)

          yield tax_category, tax_rate, Money.new(basis_amounts[index]), Money.new(booked_amounts[index])
        end
      end

      def allowances_per_tax_rate
        rates = amounts.lines.keys.each_with_object(Hash.new(0)) do |item, discounts|
          discounts[item.fee.taxes_rate] += item.fee.precise_coupons_amount_cents * item.fee_rate unless item.fee.amount_cents.zero?
        end.sort.to_h
        return rates unless credit_note.issued_on_void?

        rates.keys.zip(Integrations::Aggregator::Taxes::Allocation.call(amounts.discount, rates.values)).to_h
      end

      private

      def amounts
        @amounts ||= credit_note.export_amounts(credit_note.items.order(:amount_cents, :created_at, :id))
      end

      def void_taxes_by_rate(rates)
        return unless credit_note.issued_on_void?

        # Keep the existing allocation for fees that combine several tax rates.
        taxes = credit_note.applied_taxes.group_by(&:tax_rate)
        taxes.transform_values { it.sum(&:amount_cents) } if rates.all? { |rate| rate.zero? || taxes.key?(rate) }
      end

      def prorated_tax_amount(item, attribute)
        if item.fee.amount_cents.zero?
          0.to_d
        else
          item.fee.public_send(attribute) * item.precise_amount_cents / item.fee.amount_cents
        end
      end
    end
  end
end
