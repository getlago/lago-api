# frozen_string_literal: true

module CreditNotes
  class ComputeTaxesService < BaseService
    Result = BaseResult[:credit_note, :coupons_adjustment_amount_cents]

    def initialize(credit_note:, adjust_rounding: false)
      @credit_note = credit_note
      @adjust_rounding = adjust_rounding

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

    attr_reader :credit_note, :adjust_rounding

    def coupon_adjustment(taxes_result)
      coupon = taxes_result.coupons_adjustment_amount_cents
      return coupon.round unless credit_note.cumulative_rounding? && coupon.positive?
      return credit_note.wallet_credit_amounts.coupon unless credit_note.invoice.voided?

      available = credit_note.total_adjustment_amount_cents
      return available if taxes_result.wallet_adjustment_amount_cents.zero?

      # Carry the unbooked coupon fraction forward when the rounded net used the whole line.
      previous = credit_note.preceding_credit_notes
      carry = previous.sum(:precise_coupons_adjustment_amount_cents) - previous.sum(:coupons_adjustment_amount_cents)
      (coupon + carry).round.clamp(0, available)
    end

    def assign_tax_amounts(taxes_result)
      if credit_note.cumulative_rounding? && credit_note.invoice.applied_taxes.many?
        amounts = cumulative_tax_amounts(taxes_result.applied_taxes)
        credit_note.taxes_amount_cents = amounts.sum
        return amounts
      end

      credit_note.taxes_amount_cents = if credit_note.cumulative_rounding?
        cumulative_taxes_amount_cents
      else
        if adjust_rounding
          credit_note.precise_taxes_amount_cents -= credit_note.invoice.credit_notes.sum(&:taxes_rounding_adjustment)
        end
        credit_note.precise_taxes_amount_cents.round
      end
      Integrations::Aggregator::Taxes::Allocation.call(credit_note.taxes_amount_cents, taxes_result.precise_tax_amounts)
    end

    def cumulative_tax_amounts(taxes)
      remaining = remaining_tax_by_rate
      include_remaining_taxes(taxes, remaining) if credit_note.invoice_void
      due = taxes.map { |tax| remaining[[tax.tax_code, tax.tax_rate]] }
      if credit_note.invoice_void
        Integrations::Aggregator::Taxes::Allocation.call(cumulative_taxes_amount_cents, due)
      else
        Integrations::Aggregator::Taxes::Allocation.round_shares(due)
      end
    end

    # A previous note can exhaust a fee but leave a rounding cent at its rate.
    # Keep that tax on the void without crediting its fee a second time.
    def include_remaining_taxes(taxes, remaining)
      invoice = credit_note.invoice
      present = taxes.to_set { |tax| [tax.tax_code, tax.tax_rate] }
      invoice.applied_taxes.each do |tax|
        key = [tax.tax_code, tax.tax_rate]
        next if present.include?(key) || remaining[key].zero?

        taxes << CreditNote::AppliedTax.from_invoice_tax(tax, invoice:)
      end
    end

    def remaining_tax_by_rate
      invoice = credit_note.invoice
      credited = credited_tax_amounts
      amounts = credit_note.credited_amounts_including_items
      fees = invoice.fees.index_by(&:id)
      groups = invoice.booked_tax_by_fee_tax.group_by do |row, _|
        invoice.applied_tax_for(row) if row.is_a?(Fee::AppliedTax)
      end

      groups.each_with_object(Hash.new(0.to_d)) do |(tax, rows), remaining|
        next unless tax

        key = [tax.tax_code, tax.tax_rate]
        target = if credit_note.invoice_void
          # A void splits the entire remaining invoice. Weight its fixed VAT by the
          # cents left per rate so neither note can exceed what was booked.
          rows.sum(&:last)
        elsif tax.provider_tax?
          rows.sum(0.to_d) do |row, booked|
            gross = fees.fetch(row.fee_id).amount_cents
            gross.positive? ? booked.to_d * amounts.fetch(row.fee_id, 0) / gross : 0
          end
        else
          native_tax_target(tax, rows, fees, amounts)
        end
        remaining[key] = [target - credited.fetch(key, 0), 0.to_d].max
      end
    end

    # Native VAT rounds once per rate. The invoice's whole cents only cap partial
    # credits and settle the last one, regardless of which fees received rounding cents.
    def native_tax_target(tax, rows, fees, amounts)
      booked = rows.sum(&:last).to_d
      complete = true
      base = rows.sum(0.to_d) do |row, _|
        fee = fees.fetch(row.fee_id)
        next 0 unless fee.amount_cents.positive? && fee.taxable?

        credited = amounts.fetch(fee.id, 0)
        complete = false if credited < fee.amount_cents
        fee.sub_total_excluding_taxes_amount_cents.to_d * credited / fee.amount_cents
      end

      complete ? booked : [base * tax.tax_rate.to_d / 100, booked].min
    end

    def credited_tax_amounts
      CreditNote::AppliedTax.where(organization_id: credit_note.organization_id,
        credit_note_id: credit_note.preceding_credit_notes.select(:id)).group(:tax_code, :tax_rate).sum(:amount_cents)
    end

    def cumulative_taxes_amount_cents
      return 0 if !credit_note.invoice_void && credit_note.precise_taxes_amount_cents.zero?

      previous = credit_note.preceding_credit_notes
      remaining = credit_note.invoice.taxes_amount_cents - previous.sum(:taxes_amount_cents)
      return 0 unless remaining.positive?

      if credit_note.invoice_void
        # Estimate the whole balance, then split its VAT using the requested gross amount.
        requested = credit_note.credit_amount_cents + credit_note.refund_amount_cents
        return remaining if requested.zero?

        return (requested - credit_note.sub_total_excluding_taxes_amount_cents).clamp(0, remaining)
      end

      # Stored fractional tax shares can add up to just under a half-cent tie.
      return remaining if adjust_rounding

      precise = previous.sum(:precise_taxes_amount_cents)
      amount = (precise + credit_note.precise_taxes_amount_cents).round - precise.round
      [amount, remaining].min
    end
  end
end
