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
      credit_note.taxes_rate = taxes_result.taxes_rate

      amounts = assign_tax_amounts(taxes_result)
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
      return credit_note.wallet_credit_amounts.coupon unless credit_note.invoice.voided?

      available = credit_note.total_adjustment_amount_cents
      return available if taxes_result.wallet_adjustment_amount_cents.zero?

      # Carry the unbooked coupon fraction forward when the rounded net used the whole line.
      previous = credit_note.preceding_credit_notes
      carry = previous.sum(:precise_coupons_adjustment_amount_cents) - previous.sum(:coupons_adjustment_amount_cents)
      (coupon + carry).round.clamp(0, available)
    end

    def assign_tax_amounts(taxes_result)
      if credit_note.before_tax_wallet? && credit_note.invoice.applied_taxes.many?
        amounts = cumulative_tax_amounts(taxes_result.applied_taxes)
        credit_note.taxes_amount_cents = amounts.sum
        return amounts
      end

      credit_note.taxes_amount_cents = if credit_note.before_tax_wallet?
        wallet_taxes_amount_cents
      else
        if adjust_rounding
          credit_note.precise_taxes_amount_cents -= credit_note.invoice.credit_notes.sum(&:taxes_rounding_adjustment)
        end
        credit_note.precise_taxes_amount_cents.round
      end
      Integrations::Aggregator::Taxes::Allocation.call(credit_note.taxes_amount_cents, taxes_result.precise_tax_amounts)
    end

    def cumulative_tax_amounts(taxes)
      invoice = credit_note.invoice
      amounts = credit_note.credited_amounts_including_items
      fees = invoice.fees.index_by(&:id)
      targets = Hash.new(0.to_d)
      invoice.booked_tax_by_fee_tax.each do |row, booked|
        next unless row.is_a?(Fee::AppliedTax) && booked.positive?

        tax = invoice.applied_tax_for(row)
        gross = fees.fetch(row.fee_id).amount_cents
        next unless tax && gross.positive?

        targets[[tax.tax_code, tax.tax_rate]] += booked.to_d * amounts.fetch(row.fee_id, 0) / gross
      end

      credited = credited_tax_amounts
      due = taxes.map do |tax|
        key = [tax.tax_code, tax.tax_rate]
        [targets[key] - credited.fetch(key, 0), 0.to_d].max
      end
      # A void fixes the first note's total. The second takes the exact balance per rate.
      return Integrations::Aggregator::Taxes::Allocation.call(wallet_taxes_amount_cents, due) if invoice_void

      # Only the rates on this note can absorb rounding. Keep whole cents
      # already due to each rate and share out just the fractional remainder.
      whole = due.map(&:floor)
      fractions = due.map(&:frac)
      extra = Integrations::Aggregator::Taxes::Allocation.call(fractions.sum.round, fractions)
      whole.zip(extra).map(&:sum)
    end

    def credited_tax_amounts
      CreditNote::AppliedTax.where(organization_id: credit_note.organization_id,
        credit_note_id: credit_note.preceding_credit_notes.select(:id)).group(:tax_code, :tax_rate).sum(:amount_cents)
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
