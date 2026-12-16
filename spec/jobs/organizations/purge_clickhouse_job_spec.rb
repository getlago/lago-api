# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::PurgeClickhouseJob do
  let(:organization_ids) { [SecureRandom.uuid, SecureRandom.uuid] }
  let(:finished) { true }

  before do
    allow(Organizations::PurgeClickhouseService).to receive(:call!)
      .and_return(Organizations::PurgeClickhouseService::Result.new.tap do
        it.finished = finished
        it.deleted_counts = {"clickhouse.activity_logs" => 1}
      end)
  end

  it "purges the organizations from ClickHouse" do
    described_class.perform_now(organization_ids)

    expect(Organizations::PurgeClickhouseService).to have_received(:call!)
      .with(organization_ids:, time_budget: OrganizationDeletionRequests::PurgeService::TIME_BUDGET)
    expect(described_class).not_to have_been_enqueued
  end

  context "when ClickHouse has not applied the deletes yet" do
    let(:finished) { false }

    it "enqueues the next run" do
      described_class.perform_now(organization_ids)

      expect(described_class).to have_been_enqueued.with(organization_ids)
    end
  end

  context "when ClickHouse cannot be reached" do
    before do
      allow(Organizations::PurgeClickhouseService).to receive(:call!)
        .and_raise(Organizations::PurgeClickhouseService::TemporaryError, "ClickHouse unreachable: Net::ReadTimeout")
    end

    it "retries later" do
      described_class.perform_now(organization_ids)

      expect(described_class).to have_been_enqueued.with(organization_ids)
    end
  end
end
