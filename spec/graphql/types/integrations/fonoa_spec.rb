# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Integrations::Fonoa do
  subject { described_class }

  let(:context) { GraphQL::Query.new(LagoApiSchema, "{ __typename }").context }
  let(:integration) { create(:fonoa_integration) }

  it do
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:api_key).of_type("ObfuscatedString!")
    expect(subject).to have_field(:code).of_type("String!")
    expect(subject).to have_field(:environment).of_type("FonoaEnvironmentEnum!")
    expect(subject).to have_field(:failed_invoices_count).of_type("Int")
    expect(subject).to have_field(:has_mappings_configured).of_type("Boolean")
    expect(subject).to have_field(:lookup_enabled).of_type("Boolean!")
    expect(subject).to have_field(:name).of_type("String!")
  end

  it "exposes no other field" do
    expect(subject.fields.keys).to contain_exactly(
      "apiKey", "code", "environment", "failedInvoicesCount", "hasMappingsConfigured", "id", "lookupEnabled", "name"
    )
  end

  describe "#has_mappings_configured" do
    subject(:has_mappings_configured) { described_class.authorized_new(integration, context).has_mappings_configured }

    context "without a collection mapping" do
      it { is_expected.to be(false) }
    end

    context "with a Fonoa collection mapping of another type" do
      before { create(:fonoa_collection_mapping, integration:, mapping_type: :coupon) }

      it { is_expected.to be(false) }
    end

    context "with a Fonoa fallback item mapping" do
      before { create(:fonoa_collection_mapping, integration:, mapping_type: :fallback_item) }

      it { is_expected.to be(true) }
    end
  end

  describe "#lookup_enabled" do
    subject(:lookup_enabled) { described_class.authorized_new(integration, context).lookup_enabled }

    let(:integration) { create(:fonoa_integration, settings: {environment: "test", lookup_enabled: true}) }

    it { is_expected.to be(true) }

    context "when the setting is missing" do
      let(:integration) { create(:fonoa_integration, settings: {environment: "test"}) }

      it { is_expected.to be(false) }
    end
  end

  describe "#failed_invoices_count" do
    subject(:failed_invoices_count) { described_class.authorized_new(integration, context).failed_invoices_count }

    let(:organization) { integration.organization }

    before do
      tax_failed = create(:invoice, :failed, organization:)
      create(:error_detail, owner: tax_failed, organization:, error_code: "tax_error")
      other_failed = create(:invoice, :failed, organization:)
      create(:error_detail, owner: other_failed, organization:, error_code: "not_provided")
    end

    it "counts the failed invoices of the organization with a tax error" do
      expect(failed_invoices_count).to eq(1)
    end
  end
end
