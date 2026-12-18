# frozen_string_literal: true

module CreditNotes
  # Ordinary notes consume whole fee cents. Round the cumulative net once for
  # fees sharing a discount split, so a coupon-only line cannot move wallet cents.
  class WalletCreditAmounts
    attr_reader :subtotal, :coupon

    def initialize(fees, previous, current, invoice_void: false)
      @subtotal = 0
      @coupon = 0
      fees = fees.select { it.amount_cents.positive? }
      @coupons = booked_coupons(fees)
      # A void prorates the entire balance. Rounding each discount group separately
      # could move a cent between the requested note and its remainder.
      groups = invoice_void ? {coupon_share(fees) => fees} : fees.group_by { |fee| coupon_share([fee]) }
      groups.each do |share, group|
        before = amounts(group, previous, share)
        after = amounts(group, current, share)
        @subtotal += after.first - before.first
        @coupon += after.last - before.last
      end
    end

    private

    # Allocate the invoice coupon once, before grouping. A wallet can already
    # have taken the last cent of a fee whose coupon share was fractional.
    def booked_coupons(fees)
      coupons = fees.index_with { it.precise_coupons_amount_cents.floor }
      extra = fees.sum(&:precise_coupons_amount_cents).round - coupons.values.sum
      return coupons if extra.zero?

      eligible = fees.select do |fee|
        fee.precise_coupons_amount_cents.frac.positive? &&
          coupons.fetch(fee) + fee.precise_wallet_coverage_before_tax_amount_cents < fee.amount_cents
      end
      eligible.sort_by { |fee| [-fee.precise_coupons_amount_cents.frac, fee.created_at, fee.id] }
        .first(extra).each { |fee| coupons[fee] += 1 }
      coupons
    end

    def discount(fee)
      @coupons.fetch(fee) + fee.precise_wallet_coverage_before_tax_amount_cents
    end

    def coupon_share(fees)
      total = fees.sum { |fee| discount(fee) }
      total.zero? ? 0.to_d : fees.sum { |fee| @coupons.fetch(fee) } / total
    end

    def amounts(fees, credited, share)
      gross = fees.sum { |fee| credited.fetch(fee.id, 0) }
      net = fees.sum do |fee|
        (fee.amount_cents - discount(fee)) * credited.fetch(fee.id, 0) / fee.amount_cents
      end.round

      # Only split cents left after rounding the net. Both adjustments must
      # increase monotonically as the same fees are credited in smaller parts.
      [net, ((gross.round - net) * share).round]
    end
  end
end
