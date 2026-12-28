# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::FonoaIntegration do
  subject(:fonoa_integration) { build(:fonoa_integration) }

  it { is_expected.to validate_presence_of(:name) }
  it { is_expected.to validate_presence_of(:api_key) }
  it { is_expected.to have_many(:error_details) }

  describe "validations" do
    it "validates uniqueness of the code" do
      expect(fonoa_integration).to validate_uniqueness_of(:code).scoped_to(:organization_id)
    end

    it "accepts the production and test environments" do
      expect(fonoa_integration).to validate_inclusion_of(:environment).in_array(%w[production test])
    end

    context "with an unknown environment" do
      before { fonoa_integration.environment = "staging" }

      it "is not saved" do
        expect(fonoa_integration.save).to be(false)
        expect(fonoa_integration.errors[:environment]).to eq(["value_is_invalid"])
        expect(fonoa_integration).not_to be_persisted
      end
    end

    ["fonoa-key\n", "fonoa-key\r\n", "fonoa\tkey"].each do |api_key|
      context "with an API key that holds the control character of #{api_key.inspect}" do
        before { fonoa_integration.api_key = api_key }

        it "is invalid" do
          expect(fonoa_integration).not_to be_valid
          expect(fonoa_integration.errors[:api_key]).to eq(["invalid_api_key"])
        end
      end
    end

    context "without an environment" do
      before { fonoa_integration.environment = nil }

      it "is invalid" do
        expect(fonoa_integration).not_to be_valid
        expect(fonoa_integration.errors[:environment]).to eq(["value_is_invalid"])
      end
    end
  end

  describe "#error_details" do
    let(:fonoa_integration) { create(:fonoa_integration) }
    let(:invoice) { create(:invoice, organization: fonoa_integration.organization) }
    let(:tax_error) { create(:error_detail, owner: invoice, organization: fonoa_integration.organization, error_code: "tax_error") }

    before do
      tax_error
      create(:error_detail, owner: invoice, organization: fonoa_integration.organization, error_code: "not_provided")
    end

    it "returns only the tax errors of the organization" do
      expect(fonoa_integration.error_details).to eq([tax_error])
    end
  end

  describe "#api_key" do
    let(:fonoa_integration) { create(:fonoa_integration) }

    it "stores the key in the encrypted secrets" do
      fonoa_integration.update!(api_key: "fonoa_key_123")

      expect(fonoa_integration.reload.api_key).to eq("fonoa_key_123")
      expect(fonoa_integration.read_attribute_before_type_cast(:secrets)).not_to include("fonoa_key_123")
      expect(fonoa_integration.settings).not_to have_key("api_key")
    end
  end

  describe "#environment" do
    it "assigns and retrieve a setting" do
      fonoa_integration.environment = "production"

      expect(fonoa_integration.environment).to eq("production")
      expect(fonoa_integration.settings["environment"]).to eq("production")
    end
  end

  describe "#lookup_enabled" do
    it "assigns and retrieve a setting" do
      fonoa_integration.lookup_enabled = true

      expect(fonoa_integration.lookup_enabled).to be(true)
      expect(fonoa_integration.settings["lookup_enabled"]).to be(true)
    end

    it "casts a stored string" do
      fonoa_integration.settings["lookup_enabled"] = "true"

      expect(fonoa_integration.lookup_enabled).to be(true)
    end

    it "answers false when the setting is missing" do
      fonoa_integration.settings.delete("lookup_enabled")

      expect(fonoa_integration.lookup_enabled).to be(false)
    end
  end

  describe "#base_url" do
    context "with the production environment" do
      before { fonoa_integration.environment = "production" }

      it { expect(fonoa_integration.base_url).to eq("https://api.fonoa.com") }
    end

    context "with the test environment" do
      before { fonoa_integration.environment = "test" }

      it { expect(fonoa_integration.base_url).to eq("https://api-demo.fonoa.com") }
    end

    context "with the production environment in a sandbox" do
      subject(:fonoa_integration) do
        build(:fonoa_integration, organization: build(:organization, :sandbox), settings: {environment: "production"})
      end

      it { expect(fonoa_integration.base_url).to eq("https://api-demo.fonoa.com") }
    end
  end
end
