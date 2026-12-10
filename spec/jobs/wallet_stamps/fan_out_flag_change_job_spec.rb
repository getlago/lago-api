# frozen_string_literal: true

require "rails_helper"

RSpec.describe WalletStamps::FanOutFlagChangeJob do
  subject(:perform_job) { described_class.perform_now(organization, enabled) }

  let(:organization) { create(:organization, feature_flags: flags) }
  let(:flags) { ["top_prio_wallet_stamping"] }
  let(:enabled) { true }

  def customer_with_subscription(status: :active)
    create(:customer, organization:).tap { |customer| create(:subscription, customer:, organization:, status:) }
  end

  context "when the flag was turned on" do
    it "enqueues one recompute per customer with an active subscription" do
      with_subscription = customer_with_subscription
      other_with_subscription = customer_with_subscription
      create(:customer, organization:)
      customer_with_subscription(status: :terminated)
      create(:subscription, organization: create(:organization), customer: create(:customer))

      perform_job

      expect(WalletStamps::RecomputeJob).to have_been_enqueued.with(with_subscription)
      expect(WalletStamps::RecomputeJob).to have_been_enqueued.with(other_with_subscription)
      expect(WalletStamps::RecomputeJob).to have_been_enqueued.exactly(:twice)
      expect(WalletStamps::StopJob).not_to have_been_enqueued
    end

    it "enqueues a customer once when it has several active subscriptions" do
      customer = customer_with_subscription
      create(:subscription, customer:, organization:)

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

    it "enqueues one stop per customer of the organization that has stamp rows" do
      stamped = create(:customer, organization:)
      create(:wallet_stamp, customer: stamped)
      create(:wallet_stamp, customer: stamped, effective_from: 1.hour.from_now.change(usec: 0))
      customer_with_subscription
      create(:wallet_stamp, customer: create(:customer))

      perform_job

      expect(WalletStamps::StopJob).to have_been_enqueued.with(stamped)
      expect(WalletStamps::StopJob).to have_been_enqueued.exactly(:once)
      expect(WalletStamps::RecomputeJob).not_to have_been_enqueued
    end

    context "when the flag went back on before the job ran" do
      let(:flags) { ["top_prio_wallet_stamping"] }

      it "enqueues nothing" do
        create(:wallet_stamp, customer: create(:customer, organization:))

        perform_job

        expect(WalletStamps::StopJob).not_to have_been_enqueued
      end
    end
  end
end
