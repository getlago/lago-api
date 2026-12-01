# frozen_string_literal: true

module CatalogWallets
  class ParseAmountService < BaseService
    Result = BaseResult[:amount_cents]

    DECIMAL = /\A\d+(\.\d+)?\z/
    BIGINT_MAX = 2**63 - 1
    MAX_INTEGER_DIGITS = BIGINT_MAX.digits.size

    def initialize(amount:, currency:, field:)
      @amount = amount
      @currency = currency
      @field = field
      super
    end

    def call
      return result.single_validation_failure!(field:, error_code: "value_is_mandatory") if amount.nil?
      return invalid_failure unless well_formed?

      cents = BigDecimal(amount) * Money::Currency.new(currency).subunit_to_unit

      if cents.frac.zero? && cents.positive? && cents <= BIGINT_MAX
        result.amount_cents = cents.to_i
        result
      else
        invalid_failure
      end
    end

    private

    attr_reader :amount, :currency, :field

    # The digit count is checked before BigDecimal so an oversized string costs nothing to parse.
    def well_formed?
      amount.is_a?(String) && DECIMAL.match?(amount) && integer_digits <= MAX_INTEGER_DIGITS
    end

    def integer_digits
      amount.split(".", 2).first.sub(/\A0+(?=\d)/, "").length
    end

    def invalid_failure
      result.single_validation_failure!(field:, error_code: "value_is_invalid")
    end
  end
end
