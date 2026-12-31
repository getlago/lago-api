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
    expect(contract.reload.taxes).to match_array([tax1, tax2])
    expect(contract.applied_taxes.pluck(:organization_id).uniq).to eq([organization.id])
  end

  it "reports the taxes as changed" do
    expect(result.taxes_changed).to be(true)
  end

  context "when the contract already has the same taxes" do
    let(:tax_codes) { [tax2.code, tax1.code] }

    before do
      create(:contract_applied_tax, contract:, tax: tax1)
      create(:contract_applied_tax, contract:, tax: tax2)
    end

    it "reports the taxes as unchanged" do
      expect(result).to be_success
      expect(result.taxes_changed).to be(false)
    end

    it "keeps their links" do
      expect { result }.not_to change { contract.applied_taxes.order(:id).pluck(:id, :updated_at) }
    end
  end

  context "when a tax is added to the current ones" do
    let!(:applied_tax) { create(:contract_applied_tax, contract:, tax: tax1) }

    it "adds its link and keeps the others" do
      expect(result.taxes_changed).to be(true)
      expect(contract.taxes).to match_array([tax1, tax2])
      expect(contract.applied_taxes).to include(applied_tax)
    end
  end

  [
    ["a string", "vat_20"],
    ["a list with a null", [nil]],
    ["a list with an object", [{"code" => "vat_20"}]]
  ].each do |label, value|
    context "when tax codes are #{label}" do
      let(:tax_codes) { value }

      before { create(:contract_applied_tax, contract:, tax: tax1) }

      it "returns a validation failure without changing the taxes" do
        expect { result }.not_to change { contract.applied_taxes.pluck(:tax_id) }

        expect(result).not_to be_success
        expect(result.error.messages).to eq(tax_codes: ["value_is_invalid"])
      end
    end
  end

  context "when tax codes contain duplicates" do
    let(:tax_codes) { [tax1.code, tax1.code] }

    it "applies the tax once" do
      expect { result }.to change(contract.applied_taxes, :count).from(0).to(1)

      expect(result).to be_success
      expect(contract.taxes).to eq([tax1])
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
      expect(result.taxes_changed).to be(true)
      expect(contract.taxes).to eq([tax2])
    end
  end

  context "when tax codes are empty" do
    let(:tax_codes) { [] }

    before { create(:contract_applied_tax, contract:, tax: tax1) }

    it "removes all taxes" do
      expect { result }.to change(contract.applied_taxes, :count).from(1).to(0)

      expect(result).to be_success
      expect(contract.taxes).to be_empty
      expect(result.taxes_changed).to be(true)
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
end
