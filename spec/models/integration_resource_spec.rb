# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationResource do
  subject(:integration_resource) { build(:integration_resource) }

  let(:resource_types) do
    %i[invoice sales_order_deprecated payment credit_note subscription refund_receipt tax_calculation]
  end

  it_behaves_like "paper_trail traceable"

  it { is_expected.to belong_to(:syncable) }
  it { is_expected.to belong_to(:integration).class_name("Integrations::BaseIntegration") }
  it { is_expected.to belong_to(:organization) }

  it "declares syncable as polymorphic" do
    expect(described_class.reflect_on_association(:syncable).options).to include(polymorphic: true)
  end

  it { is_expected.to define_enum_for(:resource_type).with_values(resource_types) }

  it "keeps the stored integer of every existing resource type" do
    expect(described_class.resource_types).to eq(
      "invoice" => 0,
      "sales_order_deprecated" => 1,
      "payment" => 2,
      "credit_note" => 3,
      "subscription" => 4,
      "refund_receipt" => 5,
      "tax_calculation" => 6
    )
  end

  describe "fonoa_tax_calculation factory" do
    subject(:integration_resource) { create(:integration_resource, :fonoa_tax_calculation) }

    it "creates a tax calculation of a Fonoa integration on an invoice of the same organization" do
      expect(integration_resource).to be_tax_calculation
      expect(integration_resource.integration).to be_a(Integrations::FonoaIntegration)
      expect(integration_resource.syncable).to be_a(Invoice)
      expect(integration_resource.syncable.organization).to eq(integration_resource.organization)
    end
  end
end
