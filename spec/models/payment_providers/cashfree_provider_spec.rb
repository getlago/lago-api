# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CashfreeProvider do
  subject(:provider) { build(:cashfree_provider, organization:) }

  let(:organization) { create(:organization) }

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
