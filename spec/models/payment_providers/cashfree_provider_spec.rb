# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CashfreeProvider do
  subject(:provider) { build(:cashfree_provider, organization:) }

  let(:organization) { create(:organization) }

  describe "validations" do
    it { is_expected.to validate_presence_of(:client_id) }
    it { is_expected.to validate_presence_of(:client_secret) }
  end

  describe "#client_id" do
    it "assigns and retrieves a secret" do
      provider.client_id = "client_123"

      expect(provider.client_id).to eq("client_123")
      expect(provider.secrets_json).to include("client_id" => "client_123")
    end
  end

  describe "#client_secret" do
    it "assigns and retrieves a secret" do
      provider.client_secret = "secret_123"

      expect(provider.client_secret).to eq("secret_123")
      expect(provider.secrets_json).to include("client_secret" => "secret_123")
    end
  end

  describe "#base_url" do
    it "is the sandbox host outside production" do
      expect(provider.base_url).to eq(described_class::SANDBOX_BASE_URL)
      expect(provider).to be_test_mode_credentials
    end

    context "when Lago runs in production" do
      before { allow(Rails.env).to receive(:production?).and_return(true) }

      it "is the live host" do
        expect(provider.base_url).to eq(described_class::LIVE_BASE_URL)
        expect(provider).not_to be_test_mode_credentials
      end

      context "with a sandbox organization" do
        let(:organization) { create(:organization, :sandbox) }

        it "is the sandbox host" do
          expect(provider.base_url).to eq(described_class::SANDBOX_BASE_URL)
          expect(provider).to be_test_mode_credentials
        end
      end
    end
  end
end
