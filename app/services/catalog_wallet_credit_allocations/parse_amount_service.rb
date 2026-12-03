# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class ParseAmountService < BaseService
    Result = BaseResult[:amount_cents]

    AMOUNT_FORMAT = /\A\d+(\.\d+)?\z/
    MAX_AMOUNT_CENTS = 9_223_372_036_854_775_807

    def initialize(amount:, currency:, field:, allow_zero: false)
      @amount = amount
      @currency = currency
      @field = field
      @allow_zero = allow_zero
      super
    end

    def call
      return result.single_validation_failure!(field:, error_code: "value_is_mandatory") if amount.nil?
      return invalid_amount unless amount.is_a?(String)
      return invalid_amount unless AMOUNT_FORMAT.match?(amount)

      cents = BigDecimal(amount) * Money::Currency.new(currency).subunit_to_unit
      return invalid_amount unless cents.frac.zero?
      return invalid_amount if cents.zero? && !allow_zero
      return invalid_amount if cents > MAX_AMOUNT_CENTS

      result.amount_cents = cents.to_i
      result
    end

    private

    attr_reader :amount, :currency, :field, :allow_zero

    def invalid_amount
      result.single_validation_failure!(field:, error_code: "value_is_invalid")
    end
  end
end
