# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Webhooks::PaymentEventService do
  subject(:result) { described_class.call(payment_provider: whop_provider, event:) }

  let(:whop_provider) { create(:whop_provider) }
  let(:metadata) { {"lago_payable_type" => "Invoice", "lago_payment_provider_id" => whop_provider.id} }
  let(:event) { {"type" => "payment.succeeded", "data" => {"id" => "pay_1", "metadata" => metadata}} }

  before { allow(PaymentProviders::Whop::Payments::SyncService).to receive(:call!) }

  it "syncs a payment Lago started from the Whop API" do
    expect(result).to be_success
    expect(PaymentProviders::Whop::Payments::SyncService).to have_received(:call!)
      .with(payment_provider: whop_provider, whop_payment_id: "pay_1", event_type: "payment.succeeded")
  end

  context "when the payment was not started by Lago" do
    let(:metadata) { {} }

    it "ignores it without calling Whop" do
      expect(result).to be_success
      expect(PaymentProviders::Whop::Payments::SyncService).not_to have_received(:call!)
    end
  end

  context "when another Lago connection to the same Whop account started it" do
    let(:metadata) { {"lago_payable_type" => "Invoice", "lago_payment_provider_id" => SecureRandom.uuid} }

    it "ignores it" do
      expect(result).to be_success
      expect(PaymentProviders::Whop::Payments::SyncService).not_to have_received(:call!)
    end
  end
end
