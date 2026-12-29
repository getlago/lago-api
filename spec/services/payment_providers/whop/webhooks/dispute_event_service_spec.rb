# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Webhooks::DisputeEventService do
  subject(:result) { described_class.call(payment_provider: whop_provider, event:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:whop_provider) { create(:whop_provider, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:, status: "finalized", payment_status: "succeeded") }
  let(:payment_provider) { whop_provider }
  let(:status) { "lost" }
  let(:event) do
    JSON.parse(File.read("spec/fixtures/whop/dispute_updated_event.json")).tap { |e| e["data"]["status"] = status }
  end

  before { create(:payment, payable: invoice, payment_provider:, provider_payment_id: "pay_Lago1234567890") }

  %w[lost prevented].each do |lost_status|
    context "when the dispute is #{lost_status}" do
      let(:status) { lost_status }

      it "marks the invoice as dispute lost with Whop's reason" do
        expect(result).to be_success
        expect(invoice.reload.payment_dispute_lost_at).to eq(Time.zone.parse("2026-12-10T12:00:00Z"))
        expect(SendWebhookJob).to have_been_enqueued.with("invoice.payment_dispute_lost", invoice, provider_error: "fraudulent")
      end
    end
  end

  context "when Whop sends the lost dispute again" do
    before { invoice.update!(payment_dispute_lost_at: 1.day.ago) }

    it "does not report it twice" do
      expect(result).to be_success
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  %w[needs_response under_review won warning_closed].each do |open_status|
    context "when the dispute is #{open_status}" do
      let(:status) { open_status }

      it "leaves the invoice as it is" do
        expect(result).to be_success
        expect(invoice.reload.payment_dispute_lost_at).to be_nil
      end
    end
  end

  context "when Whop sends a dispute alert" do
    let(:alert_type) { "rapid_dispute_resolution" }
    let(:event) do
      {"type" => "dispute_alert.created", "timestamp" => "2026-12-10T12:00:00.000Z",
       "data" => {"id" => "dspa_Lago1234567890", "type" => alert_type, "reason" => "fraud", "payment_id" => "pay_Lago1234567890"}}
    end

    it "marks the invoice as dispute lost when Visa already refunded the buyer" do
      expect(result).to be_success
      expect(invoice.reload.payment_dispute_lost_at).to eq(Time.zone.parse("2026-12-10T12:00:00Z"))
      expect(SendWebhookJob).to have_been_enqueued.with("invoice.payment_dispute_lost", invoice, provider_error: "fraud")
    end

    %w[dispute_alert early_fraud_warning].each do |other_type|
      context "when it is a #{other_type}" do
        let(:alert_type) { other_type }

        it "leaves the invoice as it is" do
          expect(result).to be_success
          expect(invoice.reload.payment_dispute_lost_at).to be_nil
        end
      end
    end
  end

  context "when the payment belongs to another Lago connection to the same Whop account" do
    let(:payment_provider) { create(:whop_provider, organization:) }

    it "ignores it" do
      expect(result).to be_success
      expect(invoice.reload.payment_dispute_lost_at).to be_nil
    end
  end

  context "when the dispute names no payment" do
    before { event["data"]["payment"]["id"] = nil }

    it "ignores it" do
      expect(result).to be_success
      expect(invoice.reload.payment_dispute_lost_at).to be_nil
    end
  end
end
