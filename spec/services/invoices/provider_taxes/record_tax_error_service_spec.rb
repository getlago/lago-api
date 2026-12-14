# frozen_string_literal: true

require "rails_helper"

describe Invoices::ProviderTaxes::RecordTaxErrorService do
  subject(:result) { described_class.call(invoice:, code: "invalidAddress", message: "Address is not valid") }

  let(:invoice) { create(:invoice) }

  it "stores the tax error with its message" do
    expect { result }.to change(ErrorDetail, :count).by(1)

    expect(result).to be_success
    expect(result.error_detail).to have_attributes(
      owner: invoice,
      organization: invoice.organization,
      error_code: "tax_error",
      details: {"tax_error" => "invalidAddress", "tax_error_message" => "Address is not valid"}
    )
  end

  context "without a message" do
    subject(:result) { described_class.call(invoice:, code: "tax_provider_unavailable") }

    it "stores the code only" do
      expect(result.error_detail.details).to eq({"tax_error" => "tax_provider_unavailable"})
    end
  end

  context "when the invoice has an earlier tax error" do
    let(:earlier_error) { create(:error_detail, owner: invoice, organization: invoice.organization, error_code: "tax_error") }
    let(:other_error) { create(:error_detail, owner: invoice, organization: invoice.organization, error_code: "not_provided") }

    before do
      earlier_error
      other_error
    end

    it "replaces it and keeps the other errors" do
      result

      expect(ErrorDetail.with_discarded.find(earlier_error.id)).to be_discarded
      expect(other_error.reload).not_to be_discarded
      expect(invoice.error_details.tax_error).to eq([result.error_detail])
    end
  end
end
