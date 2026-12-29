# frozen_string_literal: true

module Contracts
  # Replaces a contract's own taxes, which its fees take after their rate card's and before its plan's.
  # An empty list removes them. The caller holds the contract's row lock, as the contract services do,
  # and acts on `taxes_changed`: draft invoices and wallets read the taxes, but creation has neither.
  class ApplyTaxesService < BaseService
    Result = BaseResult[:taxes_changed]

    def initialize(contract:, tax_codes:)
      @contract = contract
      @tax_codes = tax_codes
      super
    end

    def call
      # Strong params and GraphQL let a string or null items through, which would otherwise be ignored.
      return result.single_validation_failure!(field: :tax_codes, error_code: "value_is_invalid") unless valid_tax_codes?
      return result.not_found_failure!(resource: "tax") if (codes - taxes_by_code.keys).present?

      ActiveRecord::Base.transaction do
        current_tax_ids = contract.applied_taxes.pluck(:tax_id)
        added_taxes = taxes_by_code.values.reject { current_tax_ids.include?(it.id) }
        removed_tax_ids = current_tax_ids - taxes_by_code.values.map(&:id)

        contract.applied_taxes.where(tax_id: removed_tax_ids).destroy_all if removed_tax_ids.any?
        added_taxes.each { contract.applied_taxes.create!(tax: it, organization: contract.organization) }
        contract.applied_taxes.reset
        contract.taxes.reset
        result.taxes_changed = added_taxes.any? || removed_tax_ids.any?
      end

      result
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
