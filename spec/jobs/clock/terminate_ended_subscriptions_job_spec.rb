# frozen_string_literal: true

require "rails_helper"

describe Clock::TerminateEndedSubscriptionsJob, job: true do
  before_all do
    create_default(:organization)
    create_default(:customer)
    create_default(:plan)
  end

  subject { described_class }

  let(:ending_at) { (Time.current + 2.months).beginning_of_day }
  let!(:subscription1) { create(:subscription, ending_at:) }
  let!(:subscription2) { create(:subscription, ending_at: ending_at + 1.year) }
  let!(:subscription3) { create(:subscription, ending_at: nil) }

  it_behaves_like "a unique job" do
    let(:job_args) { [] }
  end

  describe ".perform" do
    it "enqueues a TerminateEndedSubscriptionJob for matching subscriptions" do
      current_date = Time.current + 2.months

      travel_to(current_date) do
        described_class.perform_now

        expect(Subscriptions::TerminateEndedSubscriptionJob)
          .to have_been_enqueued.with(subscription1)
        expect(Subscriptions::TerminateEndedSubscriptionJob)
          .not_to have_been_enqueued.with(subscription2)
        expect(Subscriptions::TerminateEndedSubscriptionJob)
          .not_to have_been_enqueued.with(subscription3)
      end
    end

    context "with a subscription ending in a deactivated organization" do
      include_context "with self-serve enabled"

      let(:paused_organization) { create(:organization, :deactivated) }
      let(:paused_subscription) do
        create(:subscription, ending_at:, customer: create(:customer, organization: paused_organization),
          plan: create(:plan, organization: paused_organization))
      end

      before { paused_subscription }

      it "terminates the subscriptions of the other organizations only" do
        travel_to(ending_at) do
          described_class.perform_now

          expect(Subscriptions::TerminateEndedSubscriptionJob).to have_been_enqueued.with(subscription1)
          expect(Subscriptions::TerminateEndedSubscriptionJob).not_to have_been_enqueued.with(paused_subscription)
        end
      end
    end

    context "with subscriptions ending on a nearby day" do
      let!(:subscription_ending_the_day_before) { create(:subscription, ending_at: ending_at - 1.day) }
      let!(:subscription_ending_the_day_after) { create(:subscription, ending_at: ending_at + 1.day) }

      it "does not enqueue them" do
        travel_to(ending_at) do
          described_class.perform_now

          expect(Subscriptions::TerminateEndedSubscriptionJob)
            .not_to have_been_enqueued.with(subscription_ending_the_day_before)
          expect(Subscriptions::TerminateEndedSubscriptionJob)
            .not_to have_been_enqueued.with(subscription_ending_the_day_after)
        end
      end
    end

    context "with customer timezone" do
      let(:ending_at) { DateTime.parse("2022-10-21 00:30:00") }

      before do
        subscription1.customer.update!(timezone: "America/New_York")
      end

      it "takes timezone into account" do
        current_date = ending_at

        travel_to(current_date) do
          described_class.perform_now

          expect(Subscriptions::TerminateEndedSubscriptionJob)
            .to have_been_enqueued.with(subscription1)
          expect(Subscriptions::TerminateEndedSubscriptionJob)
            .not_to have_been_enqueued.with(subscription2)
          expect(Subscriptions::TerminateEndedSubscriptionJob)
            .not_to have_been_enqueued.with(subscription3)
        end
      end
    end

    context "with a customer timezone far ahead of UTC" do
      let(:ending_at) { DateTime.parse("2022-10-20 12:00:00") }

      before { subscription1.customer.update!(timezone: "Pacific/Auckland") }

      it "enqueues subscriptions ending on the same local day but hours apart in UTC" do
        travel_to(DateTime.parse("2022-10-21 00:30:00")) do
          described_class.perform_now

          expect(Subscriptions::TerminateEndedSubscriptionJob)
            .to have_been_enqueued.with(subscription1)
        end
      end
    end

    context "with a customer timezone far behind UTC" do
      let(:ending_at) { DateTime.parse("2022-10-21 00:30:00") }

      before { subscription1.customer.update!(timezone: "Pacific/Midway") }

      it "enqueues subscriptions ending on the same local day but on the next UTC day" do
        travel_to(DateTime.parse("2022-10-20 12:00:00")) do
          described_class.perform_now

          expect(Subscriptions::TerminateEndedSubscriptionJob)
            .to have_been_enqueued.with(subscription1)
        end
      end
    end
  end
end
