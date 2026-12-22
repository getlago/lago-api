# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Payments::RefreshService do
  subject(:result) { described_class.call(payment:) }

  let(:whop_provider) { create(:whop_provider) }
  let(:payment) do
    create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_1", status: "open", payable_payment_status: "processing")
  end

  before { allow(PaymentProviders::Whop::Payments::SyncService).to receive(:call!) }

  it "reads the payment from Whop" do
    expect(result).to be_success
    expect(PaymentProviders::Whop::Payments::SyncService).to have_received(:call!).with(payment_provider: whop_provider, whop_payment_id: "pay_1")
  end

  context "when the payment is no longer processing" do
    let(:payment) { create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_1", payable_payment_status: "succeeded") }

    it "does nothing" do
      expect(result).to be_success
      expect(PaymentProviders::Whop::Payments::SyncService).not_to have_received(:call!)
    end
  end

  describe ".candidates" do
    let(:stripe_payment) { create(:payment, payable_payment_status: "processing", provider_payment_id: "pi_1", updated_at: 2.hours.ago) }

    it "selects Whop payments processing for a while, within the recovery window" do
      stale = create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_1", payable_payment_status: "processing", updated_at: 2.hours.ago)
      create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_2", payable_payment_status: "processing", updated_at: 5.minutes.ago)
      create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_3", payable_payment_status: "processing", updated_at: 2.months.ago)
      create(:payment, payment_provider: whop_provider, provider_payment_id: nil, payable_payment_status: "processing", updated_at: 2.hours.ago)
      create(:payment, payment_provider: whop_provider, provider_payment_id: "pay_4", payable_payment_status: "succeeded", updated_at: 2.hours.ago)
      stripe_payment

      expect(described_class.candidates).to contain_exactly(stale)
    end
  end
end
