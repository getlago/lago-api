# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Integrations::TaxObjects::BreakdownObject do
  subject { described_class }

  it "has the expected fields with correct types" do
    expect(subject.graphql_name).to eq("TaxBreakdownObject")
    expect(subject).to have_field(:enumed_tax_code).of_type("InvoiceAppliedTaxOnWholeInvoiceCodeEnum")
    expect(subject).to have_field(:name).of_type("String")
    expect(subject).to have_field(:rate).of_type("Float")
    expect(subject).to have_field(:tax_amount).of_type("BigInt")
    expect(subject).to have_field(:type).of_type("String")
  end

  describe "#enumed_tax_code" do
    subject(:enumed_tax_code) { run_graphql_field("TaxBreakdownObject.enumedTaxCode", item) }

    let(:item) { build(:tax_breakdown_item, name:, type: "exempt", rate: "0.00", tax_amount: 0) }

    context "when the tax applies on the whole invoice" do
      let(:name) { "Reverse charge" }

      it "returns the tax code of the item" do
        expect(enumed_tax_code).to eq("reverse_charge")
        expect(enumed_tax_code).to eq(item.tax_code)
      end
    end

    context "when the tax does not apply on the whole invoice" do
      let(:name) { "GST/HST" }

      it { is_expected.to be_nil }
    end

    context "when the provider gives no name" do
      let(:name) { nil }

      it { is_expected.to be_nil }
    end
  end
end
