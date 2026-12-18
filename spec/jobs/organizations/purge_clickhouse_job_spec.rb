# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::PurgeClickhouseJob do
  let(:organization_ids) { [SecureRandom.uuid] }
  let(:deletion_request) do
    create(:organization_deletion_request, status: :purged, purged_at: 1.hour.ago, deleted_counts: {"clickhouse.activity_logs" => 2, "customers" => 1})
  end
  let(:finished) { true }

  before do
    allow(Organizations::PurgeClickhouseService).to receive(:call!)
      .and_return(Organizations::PurgeClickhouseService::Result.new.tap do
        it.finished = finished
        it.deleted_counts = {"clickhouse.activity_logs" => 1}
      end)
  end

  around { |example| freeze_time { example.run } }

  it "purges the organizations from ClickHouse, and adds what it deleted to the request" do
    described_class.perform_now(organization_ids, deletion_request.id)

    expect(Organizations::PurgeClickhouseService).to have_received(:call!)
      .with(organization_ids:, time_budget: OrganizationDeletionRequests::PurgeService::CLICKHOUSE_WAIT)
    expect(deletion_request.reload.deleted_counts).to eq("clickhouse.activity_logs" => 3, "customers" => 1) # 2 + 1 from the sweep
    expect(deletion_request.last_error).to be_nil
    expect(described_class).not_to have_been_enqueued
  end

  context "with later sweeps to run" do
    it "enqueues the next one once done, with the rest" do
      described_class.perform_now(organization_ids, deletion_request.id, [82_800, 3_600])

      expect(described_class).to have_been_enqueued.with(organization_ids, deletion_request.id, [3_600]).at(23.hours.from_now)
    end
  end

  context "when a sweep is enqueued again by hand while one waits" do
    around do |example|
      ActiveJob::Uniqueness.reset_manager!
      example.run
      ActiveJob::Uniqueness.test_mode!
    end

    it "keeps the waiting one, whatever sweeps follow it" do
      expect do
        described_class.set(wait: 1.hour).perform_later(organization_ids, deletion_request.id, [82_800])
        described_class.perform_later(organization_ids, deletion_request.id)
      end.to change { enqueued_jobs.count }.by(1) # rubocop:disable RSpec/ExpectChange
    end
  end

  context "when ClickHouse has not applied the deletes yet" do
    let(:finished) { false }

    it "checks again a minute later, keeping the later sweeps" do
      described_class.perform_now(organization_ids, deletion_request.id, [82_800])

      expect(described_class).to have_been_enqueued.with(organization_ids, deletion_request.id, [82_800]).at(1.minute.from_now)
    end
  end

  context "when ClickHouse fails for a while after issuing deletes" do
    let(:error) do
      Organizations::PurgeClickhouseService::TemporaryError.new("ClickHouse answered 503")
        .tap { it.deleted_counts = {"clickhouse.activity_logs" => 1} }
    end

    before { allow(Organizations::PurgeClickhouseService).to receive(:call!).and_raise(error) }

    it "adds the rows of those deletes to the request, and retries later" do
      described_class.perform_now(organization_ids, deletion_request.id)

      expect(deletion_request.reload.deleted_counts).to include("clickhouse.activity_logs" => 3)
      expect(described_class).to have_been_enqueued.with(organization_ids, deletion_request.id)
      expect(OrganizationDeletionRequests::NotifyJob).not_to have_been_enqueued
    end

    context "when its retries are spent" do
      let(:job) do
        described_class.new(organization_ids, deletion_request.id).tap do
          it.exception_executions = {[Organizations::PurgeClickhouseService::TemporaryError].to_s => 5}
        end
      end

      it "records the error on the request, tells CS, and raises" do
        expect { job.perform_now }.to raise_error(Organizations::PurgeClickhouseService::TemporaryError)

        expect(deletion_request.reload).to be_purged
        expect(deletion_request.last_error).to eq(
          "class" => "Organizations::PurgeClickhouseService::TemporaryError", "message" => "ClickHouse answered 503"
        )
        expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued
          .with(deletion_request.id, "clickhouse_sweep_failed", organization_ids.first)
      end
    end
  end

  context "when ClickHouse refuses a delete" do
    before do
      allow(Organizations::PurgeClickhouseService).to receive(:call!)
        .and_raise(Organizations::PurgeClickhouseService::Error, "ClickHouse error 497")
    end

    it "records the error on the request, tells CS, and raises" do
      expect { described_class.perform_now(organization_ids, deletion_request.id) }
        .to raise_error(Organizations::PurgeClickhouseService::Error)

      expect(deletion_request.reload.last_error).to eq("class" => "Organizations::PurgeClickhouseService::Error", "message" => "ClickHouse error 497")
      expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued
        .with(deletion_request.id, "clickhouse_sweep_failed", organization_ids.first)
      expect(described_class).not_to have_been_enqueued
    end
  end

  context "when the sweep fails with another error" do
    before { allow(Organizations::PurgeClickhouseService).to receive(:call!).and_raise(ActiveRecord::ConnectionTimeoutError, "pool of 5 busy") }

    it "records the error class only, tells CS, and raises" do
      expect { described_class.perform_now(organization_ids, deletion_request.id) }.to raise_error(ActiveRecord::ConnectionTimeoutError)

      expect(deletion_request.reload.last_error).to eq("class" => "ActiveRecord::ConnectionTimeoutError")
      expect(OrganizationDeletionRequests::NotifyJob).to have_been_enqueued
        .with(deletion_request.id, "clickhouse_sweep_failed", organization_ids.first)
    end
  end
end
