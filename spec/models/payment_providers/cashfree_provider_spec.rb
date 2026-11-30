# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::CashfreeProvider do
  subject(:cashfree_provider) { build(:cashfree_provider) }

  describe "validations" do
    it { is_expected.to validate_presence_of(:client_id) }
    it { is_expected.to validate_presence_of(:client_secret) }
  end

  describe "#client_id" do
    it "assigns and retrieves a secret" do
      cashfree_provider.client_id = "client_123"

      expect(cashfree_provider.client_id).to eq("client_123")
      expect(cashfree_provider.secrets_json).to include("client_id" => "client_123")
    end
  end

  describe "#client_secret" do
    it "assigns and retrieves a secret" do
      cashfree_provider.client_secret = "secret_123"

      expect(cashfree_provider.client_secret).to eq("secret_123")
      expect(cashfree_provider.secrets_json).to include("client_secret" => "secret_123")
    end
  end
end
