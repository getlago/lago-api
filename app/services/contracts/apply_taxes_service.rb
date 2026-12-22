# frozen_string_literal: true

module Contracts
  # Replaces a contract's own taxes, which its fees take after their rate card's and before its plan's.
  # An empty list removes them. The caller holds the contract's row lock, as the contract services do,
  # and acts on `taxes_changed`: draft invoices and wallets read the taxes, but creation has neither.
  class ApplyTaxesService < BaseService
    Result = BaseResult[:applied_taxes, :taxes_changed]

    def initialize(contract:, tax_codes:)
      @contract = contract
      @tax_codes = tax_codes
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract
      # Strong params and GraphQL let a string or null items through, which would otherwise be ignored.
      return result.single_validation_failure!(field: :tax_codes, error_code: "value_is_invalid") unless valid_tax_codes?
      return result.not_found_failure!(resource: "tax") if (codes - taxes_by_code.keys).present?

      ActiveRecord::Base.transaction do
        current_tax_ids = contract.applied_taxes.pluck(:tax_id)
        requested_tax_ids = taxes_by_code.values.map(&:id)

        contract.applied_taxes.where.not(tax_id: requested_tax_ids).destroy_all
        result.applied_taxes = codes.map do |tax_code|
          contract.applied_taxes.create_with(organization: contract.organization).find_or_create_by!(tax: taxes_by_code.fetch(tax_code))
        end
        contract.applied_taxes.reset
        contract.taxes.reset
        result.taxes_changed = current_tax_ids.sort != requested_tax_ids.sort
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :contract, :tax_codes

    def valid_tax_codes?
      tax_codes.is_a?(Array) && tax_codes.all?(String)
    end

    def codes
      @codes ||= tax_codes.uniq
    end

    def taxes_by_code
      @taxes_by_code ||= contract.organization.taxes.where(code: codes).index_by(&:code)
    end
  end
end
