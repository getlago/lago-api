# frozen_string_literal: true

module CreditNotes
  # A void allocates whole cents across its lines but keeps the precise share for tax and wallet calculations.
  class ItemAmount < Data.define(:cents, :precise_cents)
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
