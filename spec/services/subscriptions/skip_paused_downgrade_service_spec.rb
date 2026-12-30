# frozen_string_literal: true

require "rails_helper"

RSpec.describe Subscriptions::SkipPausedDowngradeService do
  subject(:result) { described_class.call(subscription:, paused_from:, paused_until:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone:) }
  let(:timezone) { "UTC" }
  let(:plan) { create(:plan, organization:, interval: "monthly", amount_cents: 3100) }
  let(:new_plan) { create(:plan, organization:, interval: "monthly", amount_cents: 310) }
  let(:ending_at) { nil }
  let(:subscription) do
    create(:subscription, :calendar, organization:, customer:, plan:, ending_at:, created_at: Time.utc(2025, 12, 1),
      started_at: Time.utc(2025, 12, 1), subscription_at: Time.utc(2025, 12, 1))
  end
  let(:next_status) { :pending }
  let(:next_subscription) do
    create(:subscription, next_status, :calendar, organization:, customer:, plan: new_plan, previous_subscription: subscription,
      external_id: subscription.external_id, created_at: Time.utc(2026, 1, 10), subscription_at: Time.utc(2025, 12, 1))
  end
  let(:paused_from) { Time.utc(2026, 1, 15) }
  let(:paused_until) { Time.utc(2026, 3, 10, 14) }

  before { next_subscription }

  shared_examples "a downgrade left to the biller" do
    it "changes nothing" do
      expect(result).to be_success
      expect(subscription.reload).to be_active
      expect(next_subscription.reload.status).to eq(next_status.to_s)
    end
  end

  it "switches the plans on the due date, with no invoice" do
    expect { result }.not_to have_enqueued_job(BillSubscriptionJob)

    expect(result).to be_success
    expect(subscription.reload).to have_attributes(status: "terminated", terminated_at: Time.utc(2026, 2, 1))
    expect(next_subscription.reload).to have_attributes(status: "active", started_at: Time.utc(2026, 2, 1))
    expect(BillNonInvoiceableFeesJob).not_to have_been_enqueued
    expect(SendWebhookJob).to have_been_enqueued.with("subscription.terminated", subscription)
    expect(SendWebhookJob).to have_been_enqueued.with("subscription.started", next_subscription)
  end

  context "with a customer west of UTC" do
    let(:timezone) { "America/New_York" }

    it "switches at midnight of the customer" do
      expect(result).to be_success
      expect(next_subscription.reload.started_at).to eq(Time.utc(2026, 2, 1, 5))
    end
  end

  context "with a yearly plan" do
    let(:plan) { create(:plan, organization:, interval: "yearly", amount_cents: 36_500, bill_charges_monthly:) }
    let(:bill_charges_monthly) { false }

    it_behaves_like "a downgrade left to the biller"

    context "when its charges are billed monthly" do
      let(:bill_charges_monthly) { true }

      it "switches on the first monthly billing day, as the biller does" do
        expect(result).to be_success
        expect(next_subscription.reload.started_at).to eq(Time.utc(2026, 2, 1))
      end
    end
  end

  context "when the due date is after the pause" do
    let(:paused_until) { Time.utc(2026, 1, 31, 23) }

    it_behaves_like "a downgrade left to the biller"
  end

  context "when the pause started on the due day, before the biller ran" do
    let(:paused_from) { Time.utc(2026, 2, 1, 0, 10) }

    it "switches the plans" do
      expect(result).to be_success
      expect(next_subscription.reload).to be_active
    end

    context "when it ended the same day" do
      let(:paused_until) { Time.utc(2026, 2, 1, 14) }

      it_behaves_like "a downgrade left to the biller"
    end
  end

  context "when the due date is before the day the pause started" do
    let(:paused_from) { Time.utc(2026, 2, 5) }

    it_behaves_like "a downgrade left to the biller"
  end

  context "when the subscription ends before the due date" do
    let(:ending_at) { Time.utc(2026, 1, 20) }

    it_behaves_like "a downgrade left to the biller"
  end

  context "when the downgrade was canceled" do
    let(:next_status) { :canceled }

    it_behaves_like "a downgrade left to the biller"
  end

  context "with a payment rule" do
    before { create(:payment_subscription_activation_rule, subscription: next_subscription) }

    it "ignores it for a plan paid in arrears" do
      expect(result).to be_success
      expect(next_subscription.reload).to be_active
    end

    context "when the new plan is paid in advance" do
      let(:new_plan) { create(:plan, organization:, interval: "monthly", amount_cents: 310, pay_in_advance: true) }

      it_behaves_like "a downgrade left to the biller"
    end
  end

  context "when the new subscription cannot be saved" do
    before do
      allow(Subscriptions::ActivateService).to receive(:call!).and_raise(ActiveRecord::RecordInvalid.new(next_subscription))
    end

    it "returns the failure" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ValidationFailure)
    end
  end

  context "when the activation fails" do
    before do
      allow(Subscriptions::ActivateService).to receive(:call!)
        .and_raise(BaseService::ServiceFailure.new(nil, code: "error", error_message: "error"))
    end

    it "returns the failure" do
      expect(result).to be_failure
      expect(result.error.code).to eq("error")
    end
  end

  context "without a subscription" do
    it "fails with not found" do
      expect(described_class.call(subscription: nil, paused_from:, paused_until:).error).to be_a(BaseService::NotFoundFailure)
    end
  end
end
