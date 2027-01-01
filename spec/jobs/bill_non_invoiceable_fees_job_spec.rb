# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillNonInvoiceableFeesJob do
  describe "#lock_key_arguments" do
    let(:customer) { create(:customer, timezone: "Europe/Paris") }
    let(:subscription) { create(:subscription, customer:) }
    let(:subscriptions) { [subscription] }

    def lock_key_arguments(subscriptions, billing_at)
      described_class.new(subscriptions, billing_at).lock_key_arguments
    end

    it "normalizes billing_at to the date in the customer timezone" do
      billing_at = Time.zone.parse("2024-01-15 23:10:00.123456 UTC")

      expect(lock_key_arguments(subscriptions, billing_at)).to eq([subscriptions, Date.new(2024, 1, 16)])
    end

    it "is the same for two hourly runs on the same day in the customer timezone" do
      first_run = Time.zone.parse("2024-01-15 23:10:00.187725 UTC")
      second_run = Time.zone.parse("2024-01-16 00:10:00.204512 UTC")

      expect(lock_key_arguments(subscriptions, first_run)).to eq(lock_key_arguments(subscriptions, second_run))
    end

    it "differs between days in the customer timezone" do
      before_midnight = Time.zone.parse("2024-01-15 22:10:00 UTC")
      after_midnight = Time.zone.parse("2024-01-15 23:10:00 UTC")

      expect(lock_key_arguments(subscriptions, before_midnight))
        .not_to eq(lock_key_arguments(subscriptions, after_midnight))
    end

    it "differs between subscriptions" do
      billing_at = Time.zone.parse("2024-01-15 10:10:00 UTC")
      other_subscription = create(:subscription, customer:)

      expect(lock_key_arguments([subscription], billing_at))
        .not_to eq(lock_key_arguments([other_subscription], billing_at))
    end

    context "when a subscription is terminated" do
      let(:terminated_subscription) { create(:subscription, :terminated, customer:) }
      let(:billing_at) { Time.zone.parse("2024-01-15 10:10:00.123456 UTC") }

      it "keeps the exact billing_at" do
        expect(lock_key_arguments([terminated_subscription], billing_at)).to eq([[terminated_subscription], billing_at])
      end

      it "keeps the exact billing_at when grouped with an active subscription" do
        group = [terminated_subscription, subscription]

        expect(lock_key_arguments(group, billing_at)).to eq([group, billing_at])
      end
    end

    context "when subscriptions are empty" do
      it "returns the arguments unchanged" do
        billing_at = Time.zone.parse("2024-01-15 10:10:00 UTC")

        expect(lock_key_arguments([], billing_at)).to eq([[], billing_at])
      end
    end
  end
end
