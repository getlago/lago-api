# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::ApplyTaxesService do
  subject(:result) { described_class.call(contract:, tax_codes:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:tax1) { create(:tax, organization:) }
  let(:tax2) { create(:tax, organization:) }
  let(:tax_codes) { [tax1.code, tax2.code] }

  it "applies the organization taxes to the contract" do
    expect { result }.to change(contract.applied_taxes, :count).from(0).to(2)

    expect(result).to be_success
    expect(result.applied_taxes.map(&:tax)).to match_array([tax1, tax2])
    expect(contract.reload.taxes).to match_array([tax1, tax2])
    expect(contract.applied_taxes.pluck(:organization_id).uniq).to eq([organization.id])
  end

  context "when the contract has fees on invoices" do
    let(:invoice) { create(:invoice, organization:, customer:, status: invoice_status) }
    let(:invoice_status) { :draft }
    let(:other_invoice) { create(:invoice, :draft, organization:, customer:) }

    def create_contract_fee(invoice, contract)
      contract_rate_card = create(:contract_rate_card, organization:, contract:)
      rate_card_rate = create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card)
      create(:product_fee, organization:, invoice:, contract:, contract_rate_card:, rate_card_rate:)
    end

    before do
      create_contract_fee(invoice, contract)
      # A draft billing another contract of the customer.
      create_contract_fee(other_invoice, create(:contract, organization:, customer:))
    end

    it "marks its draft invoices for refresh and updates their timestamp when the taxes change" do
      invoice.update!(updated_at: 1.day.ago)
      previous_updated_at = invoice.updated_at

      result

      expect(invoice.reload.ready_to_be_refreshed).to be(true)
      expect(invoice.updated_at).to be > previous_updated_at
      expect(other_invoice.reload.ready_to_be_refreshed).to be(false)
    end

    it "does not mark a draft invoice when the taxes do not change" do
      create(:contract_applied_tax, contract:, tax: tax1)
      create(:contract_applied_tax, contract:, tax: tax2)

      expect { result }.not_to change { invoice.reload.ready_to_be_refreshed }
    end

    context "when every tax is removed" do
      let(:tax_codes) { [] }

      before { create(:contract_applied_tax, contract:, tax: tax1) }

      it "marks a draft invoice for refresh" do
        expect { result }.to change { invoice.reload.ready_to_be_refreshed }.from(false).to(true)
      end
    end

    context "when the invoice is finalized" do
      let(:invoice_status) { :finalized }

      it "does not mark the invoice for refresh" do
        expect { result }.not_to change { invoice.reload.ready_to_be_refreshed }
      end
    end
  end

  context "when tax codes contain duplicates" do
    let(:tax_codes) { [tax1.code, tax1.code] }

    it "applies the tax once" do
      expect { result }.to change(contract.applied_taxes, :count).from(0).to(1)

      expect(result).to be_success
      expect(result.applied_taxes.map(&:tax)).to eq([tax1])
    end
  end

  context "when the contract already has taxes" do
    let(:tax_codes) { [tax2.code] }

    before do
      create(:contract_applied_tax, contract:, tax: tax1)
      contract.taxes.load
    end

    it "replaces the existing taxes" do
      expect { result }.not_to change(contract.applied_taxes, :count)

      expect(result).to be_success
      expect(contract.taxes).to eq([tax2])
    end
  end

  context "when tax codes are empty" do
    let(:tax_codes) { [] }

    before { create(:contract_applied_tax, contract:, tax: tax1) }

    it "removes all taxes" do
      expect { result }.to change(contract.applied_taxes, :count).from(1).to(0)

      expect(result).to be_success
      expect(result.applied_taxes).to be_empty
    end
  end

  context "when a tax code does not exist" do
    let(:tax_codes) { [tax1.code, "unknown"] }

    before { create(:contract_applied_tax, contract:, tax: tax2) }

    it "returns a tax not found failure without changing the taxes" do
      expect { result }.not_to change { contract.applied_taxes.pluck(:tax_id) }

      expect(result).not_to be_success
      expect(result.error.resource).to eq("tax")
    end
  end

  context "when the tax belongs to another organization" do
    let(:tax_codes) { [create(:tax).code] }

    it "returns a tax not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("tax")
    end
  end

  context "when the contract is nil" do
    let(:contract) { nil }

    it "returns a contract not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("contract")
    end
  end
end
