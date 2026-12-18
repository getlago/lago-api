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
      taxes_result = ApplyTaxesService.call(invoice: credit_note.invoice, items: credit_note.items, invoice_void:)
      return result.fail_with_error!(taxes_result.error) unless taxes_result.success?

      credit_note.precise_coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents
      credit_note.precise_taxes_amount_cents = taxes_result.precise_taxes_amount_cents
      credit_note.taxes_rate = taxes_result.taxes_rate

      if invoice_void
        reconcile_void_amounts(taxes_result.remaining_tax_amounts.sum)
      else
        credit_note.coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents.round
        if adjust_rounding
          credit_note.precise_taxes_amount_cents -= credit_note.invoice.credit_notes.sum(&:taxes_rounding_adjustment)
        end
        credit_note.taxes_amount_cents = credit_note.precise_taxes_amount_cents.round
      end

      weights = taxes_result.remaining_tax_amounts || taxes_result.precise_tax_amounts
      amounts = Integrations::Aggregator::Taxes::Allocation.call(credit_note.taxes_amount_cents, weights)
      taxes_result.applied_taxes.each_with_index { |tax, index| tax.amount_cents = amounts[index] }
      taxes_result.applied_taxes.each { |applied_tax| credit_note.applied_taxes << applied_tax }

      result.credit_note = credit_note
      result.coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents
      result
    end

    private

    attr_reader :credit_note, :adjust_rounding, :invoice_void

    # The void fixes the total up front. The final note takes the invoice's remaining tax cents.
    def reconcile_void_amounts(remaining_tax)
      total = credit_note.credit_amount_cents + credit_note.refund_amount_cents
      net = credit_note.sub_total_excluding_taxes_amount_cents
      credit_note.taxes_amount_cents = adjust_rounding ? remaining_tax : (total - net).clamp(0, remaining_tax)
      credit_note.coupons_adjustment_amount_cents = credit_note.items.sum(&:amount_cents) + credit_note.taxes_amount_cents - total
    end
  end
end
