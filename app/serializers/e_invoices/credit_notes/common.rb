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
        adjustments = allowances_per_tax_rate
        basis_amounts = grouped_items.map do |tax_rate, items|
          line_total_cents(items) - adjustments.fetch(tax_rate, 0)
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
        if credit_note.before_tax_wallet?
          line_total_cents.round - credit_note.sub_total_excluding_taxes_amount_cents
        else
          credit_note.precise_adjustment_amount_cents
        end
      end

      def allowances_per_tax_rate
        rates = credit_note.items.each_with_object(Hash.new(0)) do |item, sums|
          sums[item.fee.taxes_rate] += item_allowance(item)
        end.sort.to_h
        if credit_note.before_tax_wallet?
          rates.keys.zip(Integrations::Aggregator::Taxes::Allocation.call(allowances, rates.values)).to_h
        else
          rates
        end
      end

      private

      def line_total_cents(items = credit_note.items)
        items.sum { |item| credit_note.line_amount_cents(item) }
      end

      # Match the credit note's split on wallet invoices, preserving the original coupon-only calculation.
      def item_allowance(item)
        if credit_note.before_tax_wallet?
          item.credited_portion(item.fee.precise_coupons_amount_cents) + item.precise_wallet_adjustment_amount_cents
        elsif item.fee.amount_cents.zero?
          0.to_d
        else
          item.fee.precise_coupons_amount_cents * item.precise_amount_cents.fdiv(item.fee.precise_amount_cents)
        end
      end
    end
  end
end
