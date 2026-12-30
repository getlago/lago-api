# frozen_string_literal: true

module CreditNotes
  # Credit the difference between two cumulative amounts. Four quarters of
  # a 50-cent balance then return 13, 12, 13 and 12 cents.
  class WalletCreditAmounts
    attr_reader :subtotal, :coupon, :tax

    def self.subtotals_by_item(credit_note, items: credit_note.items)
      new(credit_note, items:).subtotals_by_item(credit_note.sub_total_excluding_taxes_amount_cents)
    end

    def subtotals_by_item(booked = subtotal)
      return @subtotals_by_item if @subtotals_by_item.values.sum == booked

      # A split void sets its own subtotal. Keep whole-cent lines intact when distributing the difference.
      fixed, fractional = @subtotals_by_item.keys.sort_by { |item| [item.fee_id, item.id] }
        .index_with(&:precise_sub_total_excluding_taxes_amount_cents)
        .partition { |_, amount| amount.frac.zero? }

      remaining = booked - fixed.sum { |_, amount| amount.to_i }
      shares = Integrations::Aggregator::Taxes::Allocation.call(remaining, fractional.map(&:last))
      fixed.to_h.transform_values(&:to_i).merge(fractional.map(&:first).zip(shares).to_h)
    end

    def initialize(credit_note, items: credit_note.items, prorate_remaining: false)
      invoice = credit_note.invoice
      previous = invoice.credit_notes.finalized
      # Documents and provider retries can run after further credits on the same fees.
      previous = previous.where(sequential_id: ...credit_note.sequential_id) if credit_note.sequential_id
      credited = CreditNoteItem.where(organization_id: invoice.organization_id, credit_note_id: previous.select(:id))
        .group(:fee_id).sum(:amount_cents)
      remaining_gross = invoice.fees.sum(&:amount_cents) - credited.values.sum if prorate_remaining

      @coupon = 0
      net = net_by_fee(invoice)
      @subtotals_by_item = items.index_with do |item|
        fee = item.fee
        next 0 if fee.amount_cents.zero?

        before = credited.fetch(fee.id, 0)
        after = before + item.amount_cents
        credited[fee.id] = after
        previous_net, previous_coupon = split(fee, net.fetch(fee.id), before)
        current_net, current_coupon = split(fee, net.fetch(fee.id), after)
        @coupon += current_coupon - previous_coupon
        current_net - previous_net
      end
      @subtotal = @subtotals_by_item.values.sum

      precise, booked, total = previous.pick("SUM(precise_taxes_amount_cents)", "SUM(taxes_amount_cents)", "SUM(total_amount_cents)")
      remaining_tax = [invoice.taxes_amount_cents - booked.to_i, 0].max
      if prorate_remaining
        # Only VoidService splits the remaining balance. A later manual credit still targets specific fees.
        remaining_subtotal = invoice.sub_total_excluding_taxes_amount_cents - (total.to_i - booked.to_i)
        share = remaining_gross.positive? ? items.sum(&:precise_amount_cents) / remaining_gross : 0
        @subtotal = (remaining_subtotal * share).round
        @tax = ((remaining_subtotal + remaining_tax) * share).round - @subtotal
        return
      end

      # Stored tax shares lose precision. The last taxed fee settles the invoiced tax exactly.
      @tax = if credit_note.precise_taxes_amount_cents.positive? && all_taxed_fees_credited?(invoice, credited)
        remaining_tax
      else
        due = (precise.to_d + credit_note.precise_taxes_amount_cents).round - booked.to_i
        due.clamp(0, remaining_tax)
      end
    end

    private

    def all_taxed_fees_credited?(invoice, credited)
      invoice.fees.all? do |fee|
        credited.fetch(fee.id, 0) == fee.amount_cents ||
          (fee.taxes_amount_cents.zero? && fee.taxes_precise_amount_cents.zero?)
      end
    end

    # A fractional coupon can leave a fraction of a cent on several fees.
    def net_by_fee(invoice)
      fees = invoice.fees.sort_by { [it.created_at, it.id] }
      amounts = Integrations::Aggregator::Taxes::Allocation.call(
        invoice.sub_total_excluding_taxes_amount_cents, fees.map(&:sub_total_excluding_taxes_amount_cents)
      )
      fees.map(&:id).zip(amounts).to_h
    end

    def split(fee, net, gross)
      subtotal = (gross.to_d * net / fee.amount_cents).round
      discount = fee.amount_cents - net
      return [subtotal, 0] if discount.zero?

      # Only split the cents left after rounding the subtotal so neither adjustment can go negative.
      coupon = discount - fee.wallet_credit_before_tax_amount_cents
      [subtotal, ((gross - subtotal).to_d * coupon / discount).round]
    end
  end
end
