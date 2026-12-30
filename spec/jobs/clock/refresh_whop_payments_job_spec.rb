# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::RefreshWhopPaymentsJob do
  let(:whop_provider) { create(:whop_provider) }

  it "enqueues a refresh of each Whop payment processing for a while" do
    stale = create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_1", payable_payment_status: "processing", updated_at: 2.hours.ago)
    create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_2", payable_payment_status: "processing", updated_at: 1.minute.ago)

    described_class.perform_now

    expect(PaymentProviders::Whop::RefreshPaymentJob).to have_been_enqueued.with(stale).once
    expect(PaymentProviders::Whop::RefreshPaymentJob).to have_been_enqueued.exactly(:once)
  end
end
