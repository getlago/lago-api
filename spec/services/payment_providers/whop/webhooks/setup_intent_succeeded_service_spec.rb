# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Webhooks::SetupIntentSucceededService do
  subject(:result) { described_class.call(payment_provider: whop_provider, event: {"type" => "setup_intent.succeeded", "data" => data}) }

  let_it_be(:organization) { create(:organization) }
  let(:whop_provider) { create(:whop_provider, organization:) }
  let(:customer) { create(:customer, organization:, payment_provider: "whop", payment_provider_code: whop_provider.code) }
  let!(:whop_customer) do
    create(:whop_customer, customer:, payment_provider: whop_provider, provider_customer_id: nil,
      settings: {setup_checkout_configuration_id: "ch_Setup1234567890"})
  end
  let(:metadata) { {"lago_customer_id" => customer.id, "lago_organization_id" => organization.id} }
  let(:data) do
    JSON.parse(File.read("spec/fixtures/whop/setup_intent_succeeded_event.json"))["data"].merge("metadata" => metadata)
  end

  it "connects the customer to the Whop member and saves the payment method as default" do
    expect(result).to be_success
    expect(whop_customer.reload.provider_customer_id).to eq("mber_Lago1234567890")
    expect(result.payment_method).to have_attributes(
      provider_method_id: "payt_Lago1234567890",
      is_default: true,
      details: {"type" => "card", "last4" => "4242", "brand" => "visa", "expiration_month" => 12, "expiration_year" => 2030}
    )
    expect(SendWebhookJob).to have_been_enqueued.with("customer.payment_provider_created", customer)
  end

  it "changes nothing when Whop delivers it again" do
    described_class.call(payment_provider: whop_provider, event: {"type" => "setup_intent.succeeded", "data" => data})

    expect { result }.not_to change { customer.payment_methods.count }
  end

  context "when the setup came through an older link" do
    let(:data) { super().merge("checkout_configuration_id" => "ch_Old1234567890") }

    it "ignores it" do
      expect(result).to be_success
      expect(whop_customer.reload.provider_customer_id).to be_nil
    end
  end

  context "when the setup did not succeed" do
    let(:data) { super().merge("status" => "processing") }

    it "ignores it" do
      expect(result).to be_success
      expect(whop_customer.reload.provider_customer_id).to be_nil
    end
  end

  context "when the setup belongs to another organization" do
    let(:metadata) { {"lago_customer_id" => customer.id, "lago_organization_id" => SecureRandom.uuid} }

    it "ignores it" do
      expect(result).to be_success
      expect(whop_customer.reload.provider_customer_id).to be_nil
    end
  end

  context "when the customer moved to another payment provider" do
    before { customer.update!(payment_provider: "stripe") }

    it "gives the customer no Whop method" do
      expect(result).to be_success
      expect(PaymentMethod.count).to eq(0)
    end
  end

  context "when the customer moved to another Whop connection" do
    before { customer.update!(payment_provider_code: create(:whop_provider, organization:).code) }

    it "gives the customer no method from this one" do
      expect(result).to be_success
      expect(PaymentMethod.count).to eq(0)
    end
  end

  context "when the customer was deleted" do
    before { customer.discard! }

    it "ignores it" do
      expect(result).to be_success
      expect(PaymentMethod.count).to eq(0)
    end
  end
end
