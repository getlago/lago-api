# frozen_string_literal: true

module Wallets
  class ValidateLimitationsService < BaseValidator
    # stored_fee_types: the fee types the wallet already holds, kept valid on update so a wallet
    # saved before a fee type was refused (such as add_on) can still be updated as it is.
    def initialize(result, stored_fee_types: [], **args)
      @stored_fee_types = Array(stored_fee_types).map(&:to_s)

      super(result, **args)
    end

    def valid?
      return true unless args[:applies_to]

      valid_allowed_fee_types?
      valid_billable_metrics?

      if errors?
        result.validation_failure!(errors:)
        return false
      end

      true
    end

    private

    attr_reader :stored_fee_types

    def valid_allowed_fee_types?
      fee_types = args[:applies_to][:fee_types]

      return true if fee_types.blank?

      incoming = Array(fee_types).map(&:to_s)
      invalid = incoming - Wallet::LIMITATION_FEE_TYPES - stored_fee_types

      add_error(field: :allowed_fee_types, error_code: "invalid_fee_types") if invalid.any?
    end

    def valid_billable_metrics?
      return true if args[:applies_to][:billable_metric_ids].blank? && args[:applies_to][:billable_metric_codes].blank?
      return true if result.billable_metrics.length == result.billable_metric_identifiers.length

      add_error(field: :billable_metrics, error_code: "invalid_identifier")
    end
  end
end
