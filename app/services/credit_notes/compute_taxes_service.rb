# frozen_string_literal: true

module CreditNotes
  class ComputeTaxesService < BaseService
    Result = BaseResult[:credit_note, :coupons_adjustment_amount_cents]

    def initialize(credit_note:, adjust_rounding: false, prorate_remaining: false)
      @credit_note = credit_note
      @adjust_rounding = adjust_rounding
      @prorate_remaining = prorate_remaining

      super()
    end

    def call
      taxes_result = ApplyTaxesService.call(invoice: credit_note.invoice, items: credit_note.items)
      return result.fail_with_error!(taxes_result.error) unless taxes_result.success?

      credit_note.precise_coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents
      credit_note.precise_taxes_amount_cents = taxes_result.precise_taxes_amount_cents
      if credit_note.before_tax_wallet?
        wallet = WalletCreditAmounts.new(credit_note, prorate_remaining:)
        credit_note.coupons_adjustment_amount_cents = wallet.coupon
        credit_note.taxes_amount_cents = wallet.tax
        credit_note.total_amount_cents = wallet.subtotal + wallet.tax
        subtotals = wallet.subtotals_by_item
        taxes_result.taxable_items.each do |tax, (items, base_rate)|
          tax.base_amount_cents = (items.sum { |item| subtotals.fetch(item) } * base_rate).round
        end
      else
        credit_note.coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents.round
        if adjust_rounding
          credit_note.precise_taxes_amount_cents -= credit_note.invoice.credit_notes.sum(&:taxes_rounding_adjustment)
        end
        credit_note.taxes_amount_cents = credit_note.precise_taxes_amount_cents.round
      end
      credit_note.taxes_rate = taxes_result.taxes_rate

      amounts = Integrations::Aggregator::Taxes::Allocation.call(credit_note.taxes_amount_cents, taxes_result.precise_tax_amounts)
      taxes_result.applied_taxes.each_with_index { |tax, index| tax.amount_cents = amounts[index] }
      taxes_result.applied_taxes.each { |applied_tax| credit_note.applied_taxes << applied_tax }

      result.credit_note = credit_note
      result.coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents
      result
    end

    private

    attr_reader :credit_note, :adjust_rounding, :prorate_remaining
  end
end
