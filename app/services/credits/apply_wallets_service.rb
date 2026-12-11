# frozen_string_literal: true

module Credits
  # Pays an invoice from the wallets that cover it: with catalog_wallets on, a contract invoice is paid by its
  # contract wallets and never by v1 wallets; every other invoice keeps v1's prepaid credit.
  class ApplyWalletsService < BaseService
    Result = BaseResult[:prepaid_credit_amount_cents]

    def initialize(invoice:)
      @invoice = invoice
      super
    end

    def call
      paid = if invoice.contract? && invoice.organization.catalog_wallets_enabled?
        CatalogWallets::PayInvoiceService.call!(
          invoice:, tax_application: CatalogWalletSettings::TAX_APPLICATIONS[:tax_on_consumption]
        )
      else
        AppliedPrepaidCreditsService.call!(invoice:)
      end

      result.prepaid_credit_amount_cents = paid.prepaid_credit_amount_cents
      result
    end

    private

    attr_reader :invoice
  end
end
