# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::ActivateAllPendingService do
  subject(:result) { described_class.call(timestamp:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:tokyo_customer) { create(:customer, organization:, timezone: "Asia/Tokyo") }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:timestamp) { Time.zone.parse("2026-09-30T00:05:00Z") }

  let(:started) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-09-30T00:00:00Z")) }
  let(:scheduled) { create(:contract, :pending, organization:, customer:, catalog_plan:, started_at: Time.zone.parse("2026-10-01T00:00:00Z")) }
  # Tokyo's Sept 30 began at 15:00 UTC the day before.
  let(:started_in_tokyo) do
    create(:contract, :pending, organization:, customer: tokyo_customer, catalog_plan:, started_at: Time.zone.parse("2026-09-29T15:00:00Z"))
  end
  let(:of_deleted_customer) do
    create(:contract, :pending, organization:, customer: create(:customer, organization:, deleted_at: 1.day.ago), catalog_plan:, started_at: Time.zone.parse("2026-09-29T00:00:00Z"))
  end

  before do
    started
    scheduled
    started_in_tokyo
    of_deleted_customer
  end

  it "enqueues an activation for each pending contract whose start has arrived" do
    expect(result).to be_success
    expect(Contracts::ActivateJob).to have_been_enqueued.exactly(2).times
    expect(Contracts::ActivateJob).to have_been_enqueued.with(started)
    expect(Contracts::ActivateJob).to have_been_enqueued.with(started_in_tokyo)
  end

  context "with started contracts without a plan" do
    let(:with_card) { create(:contract, :pending, organization:, customer:, started_at: Time.zone.parse("2026-09-29T00:00:00Z")) }
    let(:without_card) { create(:contract, :pending, organization:, customer:, started_at: Time.zone.parse("2026-09-29T00:00:00Z")) }

    before do
      create(:contract_rate_card, organization:, contract: with_card)
      without_card
    end

    it "leaves out the one that has no rate card yet" do
      expect(result).to be_success
      expect(Contracts::ActivateJob).to have_been_enqueued.with(with_card)
      expect(Contracts::ActivateJob).not_to have_been_enqueued.with(without_card)
    end
  end

  context "with a pending contract of an organization pending deletion" do
    let(:closed_organization) { create(:organization, deletion_requested_at: Time.current) }
    let(:of_closed_organization) do
      create(:contract, :pending, organization: closed_organization, customer: create(:customer, organization: closed_organization),
        catalog_plan: create(:catalog_plan, organization: closed_organization), started_at: Time.zone.parse("2026-09-29T00:00:00Z"))
    end

    before { of_closed_organization }

    it "activates the contracts of the other organizations only" do
      expect(result).to be_success
      expect(Contracts::ActivateJob).to have_been_enqueued.with(started)
      expect(Contracts::ActivateJob).not_to have_been_enqueued.with(of_closed_organization)
    end
  end

  context "with a pending contract of a deactivated organization" do
    include_context "with self-serve enabled"

    let(:paused_organization) { create(:organization, :deactivated) }
    let(:of_paused_organization) do
      create(:contract, :pending, organization: paused_organization, customer: create(:customer, organization: paused_organization),
        catalog_plan: create(:catalog_plan, organization: paused_organization), started_at: Time.zone.parse("2026-09-29T00:00:00Z"))
    end

    before { of_paused_organization }

    it "activates the contracts of the other organizations only" do
      expect(result).to be_success
      expect(Contracts::ActivateJob).to have_been_enqueued.with(started)
      expect(Contracts::ActivateJob).not_to have_been_enqueued.with(of_paused_organization)
    end
  end
end
