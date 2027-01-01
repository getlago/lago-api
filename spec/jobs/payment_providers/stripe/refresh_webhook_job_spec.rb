# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::RefreshWebhookJob do
  it "calls the refresh webhook service" do
    allow(PaymentProviders::Stripe::RefreshWebhookService).to receive(:call!)

    described_class.perform_now(instance_double(PaymentProviders::StripeProvider))

    expect(PaymentProviders::Stripe::RefreshWebhookService).to have_received(:call!)
  end

  PaymentProviders::StripeProvider::TRANSIENT_ERRORS.each do |error_class|
    context "when the service raises #{error_class}" do
      let(:stripe_provider) { create(:stripe_provider) }

      before do
        allow(PaymentProviders::Stripe::RefreshWebhookService).to receive(:call!).and_raise(error_class.new("boom"))
      end

      it "retries the job instead of dying" do
        expect { described_class.perform_now(stripe_provider) }
          .to have_enqueued_job(described_class).with(stripe_provider)
      end
    end
  end
end
