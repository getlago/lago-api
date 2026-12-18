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
      credit_note.coupons_adjustment_amount_cents = coupon_adjustment(taxes_result)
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

      amounts = tax_amounts(taxes_result)
      taxes_result.applied_taxes.each_with_index { |tax, index| tax.amount_cents = amounts[index] }
      taxes_result.applied_taxes.each { |applied_tax| credit_note.applied_taxes << applied_tax }

      result.credit_note = credit_note
      result.coupons_adjustment_amount_cents = taxes_result.coupons_adjustment_amount_cents
      result
    end

    private

    attr_reader :credit_note, :adjust_rounding, :invoice_void

    def coupon_adjustment(taxes_result)
      coupon = taxes_result.coupons_adjustment_amount_cents
      return coupon.round unless credit_note.before_tax_wallet? && coupon.positive?

      available = credit_note.total_adjustment_amount_cents
      return available if taxes_result.wallet_adjustment_amount_cents.zero?

      # Carry the unbooked coupon fraction forward when the rounded net used the whole line.
      previous = credit_note.preceding_credit_notes
      carry = previous.sum(:precise_coupons_adjustment_amount_cents) - previous.sum(:coupons_adjustment_amount_cents)
      (coupon + carry).round.clamp(0, available)
    end

    def tax_amounts(taxes_result)
      total = credit_note.taxes_amount_cents
      amounts = Integrations::Aggregator::Taxes::Allocation.call(total, taxes_result.precise_tax_amounts)
      return amounts unless credit_note.before_tax_wallet? && total.positive? && taxes_result.applied_taxes.many?

      # Repeated ties can exhaust a rate before the last note. Move only the excess
      # to rates on this note that still have booked tax left.
      remaining = remaining_tax_amounts(taxes_result.applied_taxes)
      return amounts if remaining.sum < total

      capped = amounts.zip(remaining).map(&:min)
      return amounts if capped == amounts

      room = remaining.zip(capped).map { |limit, amount| limit - amount }
      excess = Integrations::Aggregator::Taxes::Allocation.call(total - capped.sum, room)
      capped.zip(excess).map(&:sum)
    end

    def remaining_tax_amounts(taxes)
      billed = credit_note.invoice.applied_taxes.index_by { |tax| [tax.tax_code, tax.tax_rate] }
      credited = CreditNote::AppliedTax.where(organization_id: credit_note.organization_id,
        credit_note_id: credit_note.preceding_credit_notes.select(:id)).group(:tax_code, :tax_rate).sum(:amount_cents)
      taxes.map do |tax|
        key = [tax.tax_code, tax.tax_rate]
        [billed.fetch(key).amount_cents - credited.fetch(key, 0), 0].max
      end
    end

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
