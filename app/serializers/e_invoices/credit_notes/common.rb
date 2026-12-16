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
        grouped_items = credit_note.items.group_by { |item| item.fee.taxes_rate }.sort_by(&:first).to_h
        basis_amounts = grouped_items.map do |tax_rate, items|
          items.sum(&:precise_amount_cents) - (allowances_per_tax_rate[tax_rate] || 0)
        end
        booked_amounts = if credit_note.invoice.provider_taxes?
          Integrations::Aggregator::Taxes::Allocation.by_group(
            credit_note.taxes_amount_cents, grouped_items.values,
            amount: ->(item) { item.credited_portion(item.fee.taxes_amount_cents) },
            precise_amount: ->(item) { item.credited_portion(item.fee.taxes_precise_amount_cents) }
          )
        else
          precise_amounts = grouped_items.keys.zip(basis_amounts).map { |rate, basis| basis * rate.to_d / 100 }
          Integrations::Aggregator::Taxes::Allocation.call(credit_note.taxes_amount_cents, precise_amounts)
        end

        grouped_items.each_with_index do |(tax_rate, items), index|
          tax_category = tax_category_code(type: items.first.fee.fee_type, tax_rate: tax_rate)

          yield tax_category, tax_rate, Money.new(basis_amounts[index]), Money.new(booked_amounts[index])
        end
      end

      def allowances
        credit_note.precise_adjustment_amount_cents
      end

      def allowances_per_tax_rate
        credit_note.items.each_with_object(Hash.new(0)) do |item, rates|
          rates[item.fee.taxes_rate] += item_allowance(item)
        end.sort.to_h
      end

      private

      def item_allowance(item)
        # Match the credit note's split on wallet invoices, preserving the original coupon-only calculation.
        if credit_note.invoice.prepaid_credit_before_tax_amount_cents.positive?
          return item.credited_portion(item.fee.precise_coupons_amount_cents) + item.precise_wallet_adjustment_amount_cents
        end
        return 0.to_d if item.fee.amount_cents.zero?

        item.fee.precise_coupons_amount_cents * item.precise_amount_cents.fdiv(item.fee.precise_amount_cents)
      end
    end
  end
end
