# frozen_string_literal: true

module CreditNotes
  class ComputeTaxesService < BaseService
    Result = BaseResult[:credit_note, :coupons_adjustment_amount_cents]

    def initialize(credit_note:, adjust_rounding: false, invoice_void: false)
      @credit_note = credit_note
      @adjust_rounding = adjust_rounding
      @invoice_void = invoice_void

      super()
    end

    def call
      taxes_result = ApplyTaxesService.call(invoice: credit_note.invoice, items: credit_note.items)
      return result.fail_with_error!(taxes_result.error) unless taxes_result.success?

      credit_note.precise_coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents
      credit_note.coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents.round
      credit_note.precise_taxes_amount_cents = taxes_result.precise_taxes_amount_cents
      if credit_note.before_tax_wallet?
        credit_note.taxes_amount_cents = wallet_taxes_amount_cents
      else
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

    attr_reader :credit_note, :adjust_rounding, :invoice_void

    def wallet_taxes_amount_cents
      return 0 if credit_note.precise_taxes_amount_cents.zero?

      previous = credit_note.preceding_credit_notes
      remaining = credit_note.invoice.taxes_amount_cents - previous.sum(:taxes_amount_cents)
      # Stored fractional tax shares can add up to just under a half-cent tie.
      return remaining if adjust_rounding

      precise = previous.sum(:precise_taxes_amount_cents)
      amount = (precise + credit_note.precise_taxes_amount_cents).round - precise.round
      if invoice_void
        # A void starts with a fixed gross credit. Rounding both halves up would
        # otherwise change the customer's requested credit by a cent.
        requested = credit_note.credit_amount_cents + credit_note.refund_amount_cents
        tax = requested - credit_note.sub_total_excluding_taxes_amount_cents
        return tax if tax.between?(0, remaining) && (amount - tax).abs <= 1
      end

      [amount, remaining].min
    end
  end
end
