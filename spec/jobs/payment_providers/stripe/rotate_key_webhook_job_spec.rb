# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::RotateKeyWebhookJob do
  it "calls the key rotation webhook service" do
    allow(PaymentProviders::Stripe::RotateKeyWebhookService).to receive(:call!)

    described_class.perform_now(instance_double(PaymentProviders::StripeProvider))

    expect(PaymentProviders::Stripe::RotateKeyWebhookService).to have_received(:call!)
  end
end
