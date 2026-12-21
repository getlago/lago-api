# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::WhopProvider do
  subject(:whop_provider) { build(:whop_provider, sandbox:) }

  let(:sandbox) { false }

  it { is_expected.to validate_presence_of(:api_key) }
  it { is_expected.to validate_presence_of(:account_id) }

  describe "validations" do
    it "rejects an account id that is not a Whop account tag" do
      whop_provider.account_id = "user_123"

      expect(whop_provider).not_to be_valid
      expect(whop_provider.errors[:account_id]).to be_present
    end

    it "rejects a success redirect url that is not a url" do
      whop_provider.success_redirect_url = "not a url"

      expect(whop_provider).not_to be_valid
    end

    it "rejects a success redirect url that is not https, which Whop refuses" do
      whop_provider.success_redirect_url = "http://example.com/success"

      expect(whop_provider).not_to be_valid
      expect(whop_provider.errors.where(:success_redirect_url, :url_invalid)).to be_present
    end
  end

  describe ".payment_status" do
    it "reads a paid payment as paid" do
      expect(described_class.payment_status({"status" => "paid", "substatus" => "succeeded"})).to eq("paid")
    end

    it "reads a declined payment from its substatus" do
      expect(described_class.payment_status({"status" => "open", "substatus" => "failed"})).to eq("failed")
      expect(described_class.payment_status({"status" => "open", "substatus" => "blocked"})).to eq("blocked")
    end

    it "keeps a payment still collecting as it is" do
      expect(described_class.payment_status({"status" => "open", "substatus" => "pending"})).to eq("open")
      expect(described_class.payment_status({"status" => "pending", "substatus" => "pending"})).to eq("pending")
    end

    it "fails an off-session charge waiting for 3D Secure" do
      status = described_class.payment_status({"status" => "open", "substatus" => "pending"}, event_type: "payment.requires_action")

      expect(status).to eq("requires_action")
    end
  end

  describe "#determine_payment_status" do
    it "maps Whop statuses to Lago payment statuses" do
      expect(whop_provider.determine_payment_status("paid")).to eq(:succeeded)
      expect(whop_provider.determine_payment_status("open")).to eq(:processing)
      expect(whop_provider.determine_payment_status("pending")).to eq(:processing)
      expect(whop_provider.determine_payment_status("failed")).to eq(:failed)
      expect(whop_provider.determine_payment_status("requires_action")).to eq(:failed)
      expect(whop_provider.determine_payment_status("void")).to eq(:failed)
    end
  end

  describe "#api_url" do
    it "targets the production API" do
      expect(whop_provider.api_url).to eq("https://api.whop.com/api/v1")
      expect(whop_provider).not_to be_test_mode_credentials
    end

    context "with the sandbox" do
      let(:sandbox) { true }

      it "targets the sandbox API" do
        expect(whop_provider.api_url).to eq("https://sandbox-api.whop.com/api/v1")
        expect(whop_provider).to be_test_mode_credentials
      end
    end
  end

  describe "#webhook_url" do
    it "points at the Whop webhook route of the organization with the code" do
      whop_provider.code = "whop 1"

      expect(whop_provider.webhook_url)
        .to eq("#{ENV["LAGO_API_URL"]}/webhooks/whop/#{whop_provider.organization_id}?code=whop+1")
    end
  end
end
