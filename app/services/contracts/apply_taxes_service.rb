# frozen_string_literal: true

module Contracts
  # Replaces a contract's own taxes, which its fees take after their rate card's and before its plan's.
  # An empty list removes them. The caller holds the contract's row lock, as the contract services do.
  class ApplyTaxesService < BaseService
    Result = BaseResult[:applied_taxes]

    def initialize(contract:, tax_codes:)
      @contract = contract
      @tax_codes = tax_codes.uniq
      super
    end

    def call
      return result.not_found_failure!(resource: "contract") unless contract
      return result.not_found_failure!(resource: "tax") if (tax_codes - taxes_by_code.keys).present?

      ActiveRecord::Base.transaction do
        current_tax_ids = contract.applied_taxes.pluck(:tax_id)
        requested_tax_ids = taxes_by_code.values.map(&:id)

        contract.applied_taxes.where.not(tax_id: requested_tax_ids).destroy_all

        result.applied_taxes = tax_codes.map do |tax_code|
          contract.applied_taxes
            .create_with(organization: contract.organization)
            .find_or_create_by!(tax: taxes_by_code.fetch(tax_code))
        end

        contract.applied_taxes.reset
        contract.taxes.reset

        refresh_draft_invoices if current_tax_ids.sort != requested_tax_ids.sort
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :contract, :tax_codes

    def taxes_by_code
      @taxes_by_code ||= contract.organization.taxes.where(code: tax_codes).index_by(&:code)
    end

    def refresh_draft_invoices
      contract.organization.invoices.draft
        .where(id: Fee.where(contract_id: contract.id).select(:invoice_id))
        .update_all(ready_to_be_refreshed: true, updated_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end
  end
end
