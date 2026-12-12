# frozen_string_literal: true

module CatalogWallets
  class ParseAmountService < BaseService
    Result = BaseResult[:amount_cents]

    DECIMAL = /\A\d+(\.\d+)?\z/
    BIGINT_MAX = 2**63 - 1
    # Far above the longest valid amount, so an oversized string is refused before any scan.
    MAX_LENGTH = 64

    def initialize(amount:, currency:, field:, allow_zero: false)
      @amount = amount
      @currency = currency
      @field = field
      @allow_zero = allow_zero
      super
    end

    def call
      return result.single_validation_failure!(field:, error_code: "value_is_mandatory") if amount.nil?
      return invalid_failure unless well_formed?

      cents = BigDecimal(amount) * Money::Currency.new(currency).subunit_to_unit

      if cents.frac.zero? && (cents.positive? || allow_zero) && cents <= BIGINT_MAX
        result.amount_cents = cents.to_i
        result
      else
        invalid_failure
      end
    end

    private

    attr_reader :amount, :currency, :field, :allow_zero

    def well_formed?
      amount.is_a?(String) && amount.bytesize <= MAX_LENGTH && DECIMAL.match?(amount)
    end

    def invalid_failure
      result.single_validation_failure!(field:, error_code: "value_is_invalid")
    end
  end
end
