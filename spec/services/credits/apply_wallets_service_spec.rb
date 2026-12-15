# frozen_string_literal: true

require "rails_helper"

describe Credits::ApplyWalletsService do
  subject(:result) { described_class.call!(invoice:) }

  let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let(:invoice) { create(:invoice, organization:, invoice_type:) }
  let(:invoice_type) { :contract }

  before do
    allow(CatalogWallets::PayInvoiceService).to receive(:call!)
      .and_return(CatalogWallets::PayInvoiceService::Result.new.tap { it.prepaid_credit_amount_cents = 700 })
    allow(Credits::AppliedPrepaidCreditsService).to receive(:call!)
      .and_return(Credits::AppliedPrepaidCreditsService::Result.new.tap { it.prepaid_credit_amount_cents = 300 })
  end

  it "pays a contract invoice from the contract wallets, after tax" do
    expect(result.prepaid_credit_amount_cents).to eq(700)
    expect(CatalogWallets::PayInvoiceService).to have_received(:call!).with(invoice:, tax_application: "tax_on_consumption", full_coverage_only: false)
    expect(Credits::AppliedPrepaidCreditsService).not_to have_received(:call!)
  end

  context "when paying before tax" do
    subject(:result) { described_class.call!(invoice:, before_tax: true) }

    it "selects just the wallets taxed on purchase" do
      expect(result.prepaid_credit_amount_cents).to eq(700)
      expect(CatalogWallets::PayInvoiceService).to have_received(:call!).with(invoice:, tax_application: "tax_on_purchase", full_coverage_only: false)
      expect(Credits::AppliedPrepaidCreditsService).not_to have_received(:call!)
    end

    context "without the catalog_wallets flag" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

      it "never debits a v1 wallet before tax" do
        expect(result.prepaid_credit_amount_cents).to be_zero
        expect(CatalogWallets::PayInvoiceService).not_to have_received(:call!)
        expect(Credits::AppliedPrepaidCreditsService).not_to have_received(:call!)
      end
    end
  end

  context "without the catalog_wallets flag" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

    it "pays a contract invoice from v1 wallets, as before" do
      expect(result.prepaid_credit_amount_cents).to eq(300)
      expect(CatalogWallets::PayInvoiceService).not_to have_received(:call!)
    end
  end

  context "with an invoice that is not a contract's" do
    let(:invoice_type) { :subscription }

    it "pays it from v1 wallets" do
      expect(result.prepaid_credit_amount_cents).to eq(300)
      expect(CatalogWallets::PayInvoiceService).not_to have_received(:call!)
    end
  end
end
