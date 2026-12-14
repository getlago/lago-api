# frozen_string_literal: true

require "rails_helper"

RSpec.describe Payments::SetPaymentMethodAndCreateReceiptJob do
  subject(:perform) { described_class.perform_now(payment:, provider_payment_method_id:, setup_future_usage:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:payment) { create(:payment, payable: invoice, customer:, organization:) }
  let(:provider_payment_method_id) { "pm_001" }
  let(:setup_future_usage) { "off_session" }

  before do
    allow(Payments::SetPaymentMethodService).to receive(:call!).and_return(Payments::SetPaymentMethodService::Result.new)
  end

  it "sets the payment method of the payment" do
    perform

    expect(Payments::SetPaymentMethodService).to have_received(:call!).with(payment:, provider_payment_method_id:, setup_future_usage:)
    expect(PaymentReceipts::CreateJob).not_to have_been_enqueued
  end

  context "when the job was enqueued without setup_future_usage" do
    subject(:perform) { described_class.perform_now(payment:, provider_payment_method_id:) }

    it "sets the payment method without setup_future_usage" do
      perform

      expect(Payments::SetPaymentMethodService).to have_received(:call!).with(payment:, provider_payment_method_id:, setup_future_usage: nil)
    end
  end

  context "when receipts are enabled", :premium do
    before { organization.update!(premium_integrations: %w[issue_receipts]) }

    it "enqueues the receipt creation" do
      perform

      expect(PaymentReceipts::CreateJob).to have_been_enqueued.with(payment)
    end
  end

  context "when setting the payment method raises BaseService::LockAcquisitionFailure" do
    before do
      allow(Payments::SetPaymentMethodService)
        .to receive(:call!)
        .and_raise(BaseService::LockAcquisitionFailure.new(nil, code: "lock_acquisition_failed", error_message: "Failed to acquire lock"))
    end

    it "retries the job instead of dying" do
      expect { perform }.to have_enqueued_job(described_class)
    end
  end

  context "when setting the payment method raises ActiveRecord::Deadlocked" do
    before do
      allow(Payments::SetPaymentMethodService).to receive(:call!).and_raise(ActiveRecord::Deadlocked)
    end

    it "retries the job instead of dying" do
      expect { perform }.to have_enqueued_job(described_class)
    end
  end

  [
    Stripe::APIConnectionError.new("Connection refused"),
    Stripe::APIError.new("Internal error"),
    Stripe::RateLimitError.new("Too many requests")
  ].each do |error|
    context "when setting the payment method raises #{error.class}" do
      before do
        allow(Payments::SetPaymentMethodService).to receive(:call!).and_raise(error)
      end

      it "retries the job instead of dying" do
        expect { perform }.to have_enqueued_job(described_class)
      end
    end
  end
end
