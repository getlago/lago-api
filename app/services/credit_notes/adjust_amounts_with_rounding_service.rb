# frozen_string_literal: true

module CreditNotes
  class AdjustAmountsWithRoundingService < BaseService
    Result = BaseResult[:credit_note]

    def initialize(credit_note:, allocated_subtotal_cents: nil)
      @credit_note = credit_note
      @allocated_subtotal_cents = allocated_subtotal_cents

      super
    end

    def call
      if allocated_subtotal_cents
        reconcile_allocation
      else
        adjust_total
      end

      result.credit_note = credit_note
      result
    end

    private

    attr_reader :credit_note, :allocated_subtotal_cents

    delegate :invoice, to: :credit_note

    # A split already has a fixed total and subtotal. Only the tax and coupon
    # rounding can change without altering the credit requested by the customer.
    def reconcile_allocation
      credit_note.taxes_amount_cents = credit_note.total_amount_cents - allocated_subtotal_cents
      reconcile_coupon if credit_note.precise_coupons_adjustment_amount_cents.positive?

      return if invoice.applied_taxes.empty?

      remaining = remaining_tax_by_rate
      amounts = Integrations::Aggregator::Taxes::Allocation.call(credit_note.taxes_amount_cents, remaining.values)
      rows = credit_note.applied_taxes.index_by { |tax| [tax.tax_code, tax.tax_rate] }
      remaining.keys.zip(amounts).each do |tax, amount|
        row = rows[[tax.tax_code, tax.tax_rate]]
        next if row.nil? && amount.zero?

        # An earlier note can exhaust a fee but leave a tax cent at its rate.
        row ||= credit_note.applied_taxes.build(tax.attributes.slice(
          "organization_id", "tax_id", "tax_code", "tax_rate", "tax_name", "tax_description", "amount_currency"
        ))
        row.amount_cents = amount
        row.save! if row.changed?
      end
    end

    def previous_notes
      invoice.credit_notes.where.not(id: credit_note.id)
    end

    # The last note takes the unused discount, including any rounding from earlier notes.
    def reconcile_coupon
      return unless invoice.remaining_invoice_amount_cents == credit_note.total_amount_cents

      # Fee discounts include progressive credits as well as coupons.
      discount = invoice.fees.sum(&:precise_coupons_amount_cents)
      credit_note.coupons_adjustment_amount_cents = [discount.round - previous_notes.sum(:coupons_adjustment_amount_cents), 0].max
      remaining = discount - previous_notes.sum(:precise_coupons_adjustment_amount_cents)
      credit_note.precise_coupons_adjustment_amount_cents = remaining if remaining >= 0
    end

    def remaining_tax_by_rate
      credited = CreditNote::AppliedTax.where(organization_id: invoice.organization_id, credit_note_id: previous_notes.select(:id))
        .group(:tax_code, :tax_rate).sum(:amount_cents)

      booked = Hash.new(0)
      invoice.booked_tax_by_fee_tax.each do |row, amount|
        next unless row.is_a?(Fee::AppliedTax)

        booked[invoice.applied_tax_for(row)] += amount
      end
      invoice.applied_taxes.index_with do |tax|
        [booked[tax] - credited.fetch([tax.tax_code, tax.tax_rate], 0), 0].max
      end
    end

    def adjust_total
      subtotal = credit_note.total_amount_cents - credit_note.taxes_amount_cents

      items_subtotal = credit_note.precise_sub_total_excluding_taxes_amount_cents.round
      if subtotal != items_subtotal
        if subtotal > items_subtotal
          credit_note.total_amount_cents -= 1
        else
          credit_note.total_amount_cents += 1
        end

        if credit_note.credit_amount_cents > 0
          # NOTE: Adjust credit_amount_cents to make sure that we keep
          #       total_amount_cents = credit_amount_cents + refund_amount_cents
          credit_note.credit_amount_cents = credit_note.total_amount_cents - credit_note.refund_amount_cents
        else
          credit_note.refund_amount_cents = credit_note.total_amount_cents
        end

        credit_note.balance_amount_cents = credit_note.credit_amount_cents
      end
    end
  end
end
