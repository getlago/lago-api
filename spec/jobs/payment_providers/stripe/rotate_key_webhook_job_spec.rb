# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::RotateKeyWebhookJob do
  let(:stripe_provider) { create(:stripe_provider) }

  it "calls the key rotation webhook service" do
    allow(PaymentProviders::Stripe::RotateKeyWebhookService).to receive(:call!)

    described_class.perform_now(stripe_provider)

    expect(PaymentProviders::Stripe::RotateKeyWebhookService).to have_received(:call!).with(stripe_provider)
  end

  context "when Stripe fails transiently" do
    before do
      allow(PaymentProviders::Stripe::RotateKeyWebhookService).to receive(:call!).and_raise(::Stripe::RateLimitError.new("Too many requests"))
    end

    it "retries" do
      assert_performed_jobs(6, only: [described_class]) do
        expect { described_class.perform_later(stripe_provider) }.to raise_error(::Stripe::RateLimitError)
      end
    end
  end

  context "with the uniqueness lock enforced" do
    around do |example|
      ActiveJob::Uniqueness.reset_manager!
      example.run
      described_class.unlock!(stripe_provider)
      ActiveJob::Uniqueness.test_mode!
    end

    it "does not enqueue a second run for the same provider" do
      described_class.perform_later(stripe_provider)

      expect { described_class.perform_later(stripe_provider) }.not_to change { enqueued_jobs.count } # rubocop:disable RSpec/ExpectChange
    end
  end
end
