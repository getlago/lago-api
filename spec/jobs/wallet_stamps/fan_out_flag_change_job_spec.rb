# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::FanOutFlagChangeJob do
  subject(:perform_job) { described_class.perform_now(organization, enabled, flipped_at) }

  let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: flags) }
  let(:flags) { ["top_prio_wallet_stamping"] }
  let(:enabled) { true }
  let(:flipped_at) { Time.zone.parse("2026-12-05 10:00:00.789") }

  def customer_with_subscription(status: :active, wallet_code: "wallet_a", wallet_status: :active)
    create(:customer, organization:).tap do |customer|
      create(:subscription, customer:, organization:, status:)
      create(:wallet, customer:, organization:, code: wallet_code, status: wallet_status) if wallet_code != :none
    end
  end

  it "runs on the low_priority queue" do
    expect(described_class.new(organization, true).queue_name).to eq("low_priority")
  end

  context "when the flag was turned on" do
    it "enqueues one recompute per customer with an active subscription and an active wallet with a code" do
      stampable = customer_with_subscription
      other_stampable = customer_with_subscription
      customer_with_subscription(wallet_code: :none)
      customer_with_subscription(wallet_code: "")
      customer_with_subscription(wallet_code: nil)
      customer_with_subscription(wallet_status: :terminated)
      customer_with_subscription(status: :terminated)
      create(:customer, organization:)
      other_org = create(:organization)
      other_customer = create(:customer, organization: other_org)
      create(:subscription, organization: other_org, customer: other_customer)
      create(:wallet, customer: other_customer, organization: other_org, code: "wallet_a")

      perform_job

      expect(WalletStamps::RecomputeJob).to have_been_enqueued.with(stampable, true, flipped_at)
      expect(WalletStamps::RecomputeJob).to have_been_enqueued.with(other_stampable, true, flipped_at)
      expect(WalletStamps::RecomputeJob).to have_been_enqueued.exactly(:twice)
      expect(WalletStamps::StopJob).not_to have_been_enqueued
    end

    it "enqueues a customer once when it has several subscriptions and wallets" do
      customer = customer_with_subscription
      create(:subscription, customer:, organization:)
      create(:wallet, customer:, organization:, code: "wallet_b")

      perform_job

      expect(WalletStamps::RecomputeJob).to have_been_enqueued.exactly(:once)
    end

    context "when the flag went off before the job ran" do
      let(:flags) { [] }

      it "enqueues nothing" do
        customer_with_subscription

        perform_job

        expect(WalletStamps::RecomputeJob).not_to have_been_enqueued
        expect(WalletStamps::StopJob).not_to have_been_enqueued
      end
    end
  end

  context "when the flag was turned off" do
    let(:flags) { [] }
    let(:enabled) { false }

    it "enqueues one stop per customer with stamp rows or a stampable wallet, carrying the flip time" do
      stamped = create(:customer, organization:)
      create(:wallet_stamp, customer: stamped)
      create(:wallet_stamp, customer: stamped, effective_from: 1.hour.from_now.change(usec: 0))
      no_rows_yet = customer_with_subscription
      customer_with_subscription(wallet_code: :none)
      create(:customer, organization:)
      create(:wallet_stamp, customer: create(:customer))

      perform_job

      expect(WalletStamps::StopJob).to have_been_enqueued.with(stamped, flipped_at)
      expect(WalletStamps::StopJob).to have_been_enqueued.with(no_rows_yet, flipped_at)
      expect(WalletStamps::StopJob).to have_been_enqueued.exactly(:twice)
      expect(WalletStamps::RecomputeJob).not_to have_been_enqueued
    end

    it "enqueues a customer with both stamp rows and a stampable wallet once" do
      customer = customer_with_subscription
      create(:wallet_stamp, customer:)

      perform_job

      expect(WalletStamps::StopJob).to have_been_enqueued.exactly(:once)
    end

    context "when the flag is on again before the job ran" do
      let(:flags) { ["top_prio_wallet_stamping"] }

      it "still enqueues the stops, so the off window is recorded" do
        stamped = create(:customer, organization:)
        create(:wallet_stamp, customer: stamped)

        perform_job

        expect(WalletStamps::StopJob).to have_been_enqueued.with(stamped, flipped_at)
      end
    end
  end

  context "when called without a flip time, as a job enqueued before the deploy" do
    subject(:perform_job) { described_class.perform_now(organization, false) }

    let(:flags) { [] }

    it "dates the stops at the time it runs" do
      stamped = create(:customer, organization:)
      create(:wallet_stamp, customer: stamped)

      freeze_time do
        perform_job

        expect(WalletStamps::StopJob).to have_been_enqueued.with(stamped, Time.current)
      end
    end
  end
end
