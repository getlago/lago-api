# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentIntents::ExpireJob do
  let(:invoice) { create(:invoice) }

  context "with the expire service stubbed" do
    before do
      allow(PaymentIntents::ExpireService)
        .to receive(:call!).and_return(PaymentIntents::ExpireService::Result.new)
    end

    it "calls the expire service" do
      described_class.perform_now(invoice)

      expect(PaymentIntents::ExpireService).to have_received(:call!).with(invoice:, payment_intent: nil)
    end

    context "when a payment intent is given" do
      let(:payment_intent) { create(:payment_intent, invoice:) }

      it "calls the expire service for that payment intent" do
        described_class.perform_now(invoice, payment_intent)

        expect(PaymentIntents::ExpireService).to have_received(:call!).with(invoice:, payment_intent:)
      end
    end
  end

  [
    ::Stripe::APIConnectionError.new("unreachable"),
    ::Stripe::APIError.new("server error"),
    ::Stripe::RateLimitError.new("too many requests"),
    LagoHttpClient::HttpError.new(500, "server error", "https://api.whop.com"),
    Net::OpenTimeout.new,
    Net::ReadTimeout.new
  ].each do |error|
    context "when the provider call raises #{error.class}" do
      before { allow(PaymentIntents::ExpireService).to receive(:call!).and_raise(error) }

      it "retries the job" do
        expect { described_class.perform_now(invoice) }.to have_enqueued_job(described_class).with(invoice)
      end
    end
  end

  context "when the customer has no payment provider and the invoice has an active payment link" do
    let(:customer) { create(:customer, payment_provider: nil) }
    let(:invoice) { create(:invoice, customer:, organization: customer.organization) }
    let!(:payment_intent) { create(:payment_intent, invoice:, provider_session_id: "cs_123") }

    it "expires the payment link without raising" do
      expect { described_class.perform_now(invoice) }.not_to raise_error

      expect(payment_intent.reload).to be_expired
    end
  end
end
