# frozen_string_literal: true

module Coupons
  class ValidateService < BaseValidator
    def valid?
      valid_expiration_at?
      valid_fee_types?

      if errors?
        result.validation_failure!(errors:)
        return false
      end

      true
    end

    private

    def valid_expiration_at?
      return true if Validators::ExpirationDateValidator.valid?(args[:expiration_at])

      add_error(field: :expiration_at, error_code: "invalid_date")
      false
    end

    def valid_fee_types?
      fee_types = args[:applies_to]&.to_h&.deep_symbolize_keys&.dig(:fee_types)
      return true if fee_types.blank?
      return true if (Array(fee_types).map(&:to_s) - Coupon::LIMITATION_FEE_TYPES).empty?

      add_error(field: :allowed_fee_types, error_code: "invalid_fee_types")
      false
    end
  end
end
