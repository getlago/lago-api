# frozen_string_literal: true

require "rails_helper"

RSpec.describe InvoiceCustomSection do
  subject(:invoice_custom_section) { create(:invoice_custom_section) }

  let_it_be(:organization) { create_default(:organization) }

  it { is_expected.to belong_to(:organization) }
  it { is_expected.to have_many(:customer_applied_invoice_custom_sections).dependent(:destroy) }
  it { is_expected.to have_many(:billing_entity_applied_invoice_custom_sections).dependent(:destroy) }
  it { is_expected.to have_many(:subscription_applied_invoice_custom_sections).dependent(:destroy) }
  it { is_expected.to have_many(:contract_applied_invoice_custom_sections).dependent(:destroy) }

  describe "enums" do
    it do
      expect(invoice_custom_section).to define_enum_for(:section_type)
        .backed_by_column_of_type(:enum)
        .with_values(manual: "manual", system_generated: "system_generated")
        .with_prefix(:section_type)
        .with_default(:manual)
    end

    it "defines section_type enum with correct values" do
      expect(described_class.section_types).to eq(
        "manual" => "manual",
        "system_generated" => "system_generated"
      )
    end

    it "has manual as the default section_type" do
      expect(invoice_custom_section.section_type).to eq("manual")
    end
  end

  describe "default scope" do
    let(:discarded_section) { create(:invoice_custom_section, deleted_at: Time.current) }

    before { discarded_section }

    it "returns only kept sections" do
      expect(described_class.all).to eq([invoice_custom_section])
      expect(described_class.with_discarded).to match_array([invoice_custom_section, discarded_section])
    end
  end
end
