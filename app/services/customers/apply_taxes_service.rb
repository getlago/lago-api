# frozen_string_literal: true

module Customers
  class ApplyTaxesService < BaseService
    Result = BaseResult[:applied_taxes]

    def initialize(customer:, tax_codes:, new_customer: false)
      @customer = customer
      @tax_codes = tax_codes
      @new_customer = new_customer

      super
    end

    def call
      return result.not_found_failure!(resource: "customer") unless customer
      return result.not_found_failure!(resource: "tax") if (tax_codes - taxes_by_code.keys).present?

      # A customer created in the same transaction has no applied tax and no draft invoice yet.
      if new_customer
        result.applied_taxes = tax_codes.uniq.map do |tax_code|
          customer.applied_taxes.create!(tax: taxes_by_code[tax_code], organization: customer.organization)
        end
        return result
      end

      customer.applied_taxes.where(
        tax_id: customer.taxes.where.not(code: tax_codes).pluck(:id)
      ).destroy_all

      result.applied_taxes = tax_codes.map do |tax_code|
        customer.applied_taxes
          .create_with(organization: customer.organization)
          .find_or_create_by!(tax: taxes_by_code[tax_code])
      end

      customer.invoices.draft.update_all(ready_to_be_refreshed: true) # rubocop:disable Rails/SkipsModelValidations, Lago/UpdateAllUpdatedAt -- refresh flag, the job that clears it writes the change

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :customer, :tax_codes, :new_customer

    def taxes_by_code
      @taxes_by_code ||= customer.organization.taxes.where(code: tax_codes).index_by(&:code)
    end
  end
end
