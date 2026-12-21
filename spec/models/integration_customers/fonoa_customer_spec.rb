# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCustomers::FonoaCustomer do
  subject(:fonoa_customer) { build(:fonoa_customer, customer:) }

  let(:customer) { build(:customer, tax_identification_number:) }
  let(:tax_identification_number) { nil }

  describe "#lookup_status" do
    it "assigns and retrieve a setting" do
      fonoa_customer.lookup_status = "valid"
      expect(fonoa_customer.lookup_status).to eq("valid")
    end
  end

  describe "#lookup_validation_id" do
    it "assigns and retrieve a setting" do
      fonoa_customer.lookup_validation_id = "validation_123"
      expect(fonoa_customer.lookup_validation_id).to eq("validation_123")
    end
  end

  describe "#public_settings" do
    before do
      fonoa_customer.sync_with_provider = true
      fonoa_customer.lookup_status = "valid"
      fonoa_customer.lookup_validation_id = "validation_123"
    end

    it "leaves out the tax ID check results and sync_with_provider" do
      expect(fonoa_customer.public_settings).to eq({})
    end
  end

  describe "#code" do
    subject(:fonoa_customer) { create(:fonoa_customer, integration:, code: "custom_code") }

    let(:integration) { create(:fonoa_integration, code: "fonoa_main") }

    it "is always the integration code, whatever the caller sets" do
      expect(fonoa_customer.reload.code).to eq("fonoa_main")

      fonoa_customer.update!(code: "other_code")

      expect(fonoa_customer.reload.code).to eq("fonoa_main")
    end
  end

  describe "#fonoa_taxable?" do
    context "when the customer has a tax identification number" do
      let(:tax_identification_number) { "FR12345678901" }

      it { expect(fonoa_customer.fonoa_taxable?).to be(true) }
    end

    context "when the customer has no tax identification number" do
      it { expect(fonoa_customer.fonoa_taxable?).to be(false) }
    end

    context "when the tax identification number is blank" do
      let(:tax_identification_number) { "" }

      it { expect(fonoa_customer.fonoa_taxable?).to be(false) }
    end
  end
end
