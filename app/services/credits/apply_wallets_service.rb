# frozen_string_literal: true

module Credits
  # Pays an invoice from the wallets that cover it: with catalog_wallets on, a contract invoice is paid by its
  # contract wallets and never by v1 wallets; every other invoice keeps v1's prepaid credit.
  class ApplyWalletsService < BaseService
    Result = BaseResult[:prepaid_credit_amount_cents]

    def initialize(invoice:, before_tax: false, full_coverage_only: false)
      @invoice = invoice
      @before_tax = before_tax
      @full_coverage_only = full_coverage_only
      super
    end

    def call
      paid = if invoice.contract? && invoice.organization.catalog_wallets_enabled?
        stage = before_tax ? :tax_on_purchase : :tax_on_consumption
        CatalogWallets::PayInvoiceService.call!(invoice:, tax_application: CatalogWalletSettings::TAX_APPLICATIONS.fetch(stage), full_coverage_only:)
      elsif before_tax
        result.prepaid_credit_amount_cents = 0
        return result
      else
        AppliedPrepaidCreditsService.call!(invoice:)
      end

      result.prepaid_credit_amount_cents = paid.prepaid_credit_amount_cents
      result
    end

    private

    attr_reader :invoice, :before_tax, :full_coverage_only
  end
end
