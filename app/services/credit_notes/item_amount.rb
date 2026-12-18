# frozen_string_literal: true

module CreditNotes
  # A void allocates whole cents across its lines but keeps the precise share for tax and wallet calculations.
  class ItemAmount < Data.define(:cents, :precise_cents)
    # Split once at storage precision. The second note gets the complement of both
    # amounts, including any fractional tax base left on a fully rounded line.
    def self.split(items, requested:, total:)
      return [[], items] if total.zero?

      shares = items.map do |item|
        (item.fetch(:amount_cents).to_d * requested / total).round(CreditNote::DB_PRECISION_SCALE)
      end
      cents = Integrations::Aggregator::Taxes::Allocation.round_shares(shares)
      credit = []
      remainder = []
      items.each_with_index do |item, index|
        amount = item.fetch(:amount_cents)
        credit << item.merge(amount_cents: new(cents[index], shares[index]))
        remaining = new(amount - cents[index], amount - shares[index])
        remainder << item.merge(amount_cents: remaining) if remaining.precise_cents.positive?
      end
      [credit, remainder]
    end

    def self.parse(value)
      return value if value.is_a?(self)
      return new(0, 0.to_d) if value.nil?
      return unless value.is_a?(Numeric) || value.is_a?(String)

      precise = BigDecimal(value.to_s)
      new(precise.round, precise) if precise.finite?
    rescue ArgumentError
      nil
    end
  end
end
