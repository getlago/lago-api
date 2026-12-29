# frozen_string_literal: true

module CatalogWallets
  class ApplyTaxesService < BaseService
    Result = BaseResult[:applied_taxes, :taxes_changed]

    def initialize(wallet:, tax_codes:, locked_taxes: nil)
      @wallet = wallet
      @tax_codes = tax_codes.uniq
      @locked_taxes = locked_taxes
      super
    end

    def call
      return result.not_found_failure!(resource: "wallet") unless wallet

      ActiveRecord::Base.transaction do
        taxes_by_code = locked_taxes || wallet.lock_taxes_by_code(tax_codes)
        return result.not_found_failure!(resource: "tax") if (tax_codes - taxes_by_code.keys).present?

        wallet.lock! unless locked_taxes
        requested_tax_ids = taxes_by_code.values.map(&:id)

        removed = wallet.applied_taxes.where.not(tax_id: requested_tax_ids).destroy_all

        result.applied_taxes = tax_codes.map do |tax_code|
          wallet.applied_taxes
            .create_with(organization: wallet.organization)
            .find_or_create_by!(tax: taxes_by_code.fetch(tax_code))
        end

        result.taxes_changed = removed.any? || result.applied_taxes.any?(&:previously_new_record?)
        wallet.applied_taxes.reset
        wallet.taxes.reset
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :wallet, :tax_codes, :locked_taxes
  end
end
