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
        adjustments = allowances_per_tax_rate
        basis_amounts = grouped_items.map do |tax_rate, items|
          items.sum { |item| line_amount_cents(item) } - adjustments.fetch(tax_rate, 0)
        end
        booked_amounts = if credit_note.invoice.provider_taxes?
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
          tax_category = tax_category_code(type: items.first.fee.fee_type, tax_rate: tax_rate)

          yield tax_category, tax_rate, Money.new(basis_amounts[index]), Money.new(booked_amounts[index])
        end
      end

      def allowances
        if credit_note.before_tax_wallet?
          return credit_note.coupons_adjustment_amount_cents + credit_note.wallet_adjustment_amount_cents
        end

        credit_note.precise_coupons_adjustment_amount_cents
      end

      def allowances_per_tax_rate
        return wallet_allowances_per_tax_rate if credit_note.before_tax_wallet?

        credit_note.items.each_with_object(Hash.new(0)) do |item, rates|
          item_fee_rate = item.fee.amount_cents.zero? ? 0 : item.precise_amount_cents.fdiv(item.fee.precise_amount_cents)
          rates[item.fee.taxes_rate] += item.fee.precise_coupons_amount_cents * item_fee_rate
        end.sort.to_h
      end

      private

      def grouped_items
        @grouped_items ||= credit_note.items.group_by { |item| item.fee.taxes_rate }.sort.to_h
      end

      def line_amount_cents(item)
        credit_note.before_tax_wallet? ? item.amount_cents : item.precise_amount_cents
      end

      def line_total
        Money.new(credit_note.items.sum { |item| line_amount_cents(item) })
      end

      # Negative credit lines use a positive adjustment. Split the recorded cents only across discounted rates.
      def wallet_allowances_per_tax_rate
        weights = grouped_items.values.map do |items|
          items.sum { |item| item.precise_amount_cents - item.precise_sub_total_excluding_taxes_amount_cents }
        end
        grouped_items.keys.zip(Integrations::Aggregator::Taxes::Allocation.call(allowances, weights)).to_h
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
