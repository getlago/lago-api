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
      applies_to = args[:applies_to]&.to_h&.deep_symbolize_keys
      return true unless applies_to&.key?(:fee_types)
      return true if valid_fee_types_list?(applies_to[:fee_types])

      add_error(field: :allowed_fee_types, error_code: "invalid_fee_types")
      false
    end

    def valid_fee_types_list?(fee_types)
      return false unless fee_types.is_a?(Array)

      fee_types.all?(String) &&
        fee_types.uniq.length == fee_types.length &&
        (fee_types - Coupon::LIMITATION_FEE_TYPES).empty?
    end
  end
end
