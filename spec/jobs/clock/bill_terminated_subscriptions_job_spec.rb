# frozen_string_literal: true

require "rails_helper"

describe Clock::BillTerminatedSubscriptionsJob, job: true do
  subject { described_class }

  it_behaves_like "a unique job" do
    let(:job_args) { [] }
  end

  describe ".perform" do
    let(:subscription) { create(:subscription, :terminated, terminated_at: 2.hours.ago) }

    before { subscription }

    it "enqueues the terminating invoice of a terminated subscription without one" do
      expect { described_class.perform_now }
        .to have_enqueued_job(BillSubscriptionJob)
        .with([subscription], subscription.reload.terminated_at, invoicing_reason: :subscription_terminating)
    end

    context "when the terminating invoice exists" do
      before do
        create(:invoice_subscription, subscription:, invoicing_reason: :subscription_terminating)
      end

      it "does not enqueue a BillSubscriptionJob" do
        expect { described_class.perform_now }.not_to have_enqueued_job(BillSubscriptionJob)
      end
    end

    context "when the subscription was terminated less than an hour ago" do
      let(:subscription) { create(:subscription, :terminated, terminated_at: 10.minutes.ago) }

      it "does not enqueue a BillSubscriptionJob" do
        expect { described_class.perform_now }.not_to have_enqueued_job(BillSubscriptionJob)
      end
    end

    context "when the subscription was terminated more than 7 days ago" do
      let(:subscription) { create(:subscription, :terminated, terminated_at: 8.days.ago) }

      it "does not enqueue a BillSubscriptionJob" do
        expect { described_class.perform_now }.not_to have_enqueued_job(BillSubscriptionJob)
      end
    end

    context "when the termination invoice is skipped" do
      let(:subscription) { create(:subscription, :terminated, terminated_at: 2.hours.ago, on_termination_invoice: :skip) }

      it "does not enqueue a BillSubscriptionJob" do
        expect { described_class.perform_now }.not_to have_enqueued_job(BillSubscriptionJob)
      end
    end

    context "when the subscription was replaced by a next subscription" do
      before do
        create(:subscription, previous_subscription: subscription, customer: subscription.customer, plan: subscription.plan)
      end

      it "does not enqueue a BillSubscriptionJob" do
        expect { described_class.perform_now }.not_to have_enqueued_job(BillSubscriptionJob)
      end
    end

    context "when the next subscription was canceled" do
      before do
        create(:subscription, :canceled, previous_subscription: subscription, customer: subscription.customer, plan: subscription.plan)
      end

      it "enqueues the terminating invoice" do
        expect { described_class.perform_now }.to have_enqueued_job(BillSubscriptionJob)
      end
    end
  end
end
