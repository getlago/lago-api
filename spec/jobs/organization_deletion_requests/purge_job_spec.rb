# frozen_string_literal: true

require "rails_helper"

RSpec.describe OrganizationDeletionRequests::PurgeJob do
  let(:deletion_request) { create(:organization_deletion_request, purge_at: 1.minute.ago) }
  let(:resume) { false }

  before do
    allow(OrganizationDeletionRequests::PurgeService).to receive(:call!)
      .and_return(OrganizationDeletionRequests::PurgeService::Result.new.tap { it.resume = resume })
  end

  it "runs the purge of the request" do
    described_class.perform_now(deletion_request.id)

    expect(OrganizationDeletionRequests::PurgeService).to have_received(:call!).with(deletion_request:)
    expect(described_class).not_to have_been_enqueued
  end

  context "when the purge is not finished" do
    let(:resume) { true }

    it "enqueues the next run" do
      described_class.perform_now(deletion_request.id)

      expect(described_class).to have_been_enqueued.with(deletion_request.id)
    end
  end

  context "when the purge waits on ClickHouse" do
    before do
      allow(OrganizationDeletionRequests::PurgeService).to receive(:call!)
        .and_return(OrganizationDeletionRequests::PurgeService::Result.new.tap do
          it.resume = true
          it.resume_after = 1.minute
        end)
    end

    it "enqueues the next run after that delay" do
      freeze_time do
        described_class.perform_now(deletion_request.id)

        expect(described_class).to have_been_enqueued.with(deletion_request.id).at(1.minute.from_now)
      end
    end
  end

  context "without the request" do
    it "does nothing" do
      described_class.perform_now(SecureRandom.uuid)

      expect(OrganizationDeletionRequests::PurgeService).not_to have_received(:call!)
    end
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [deletion_request.id] }
  end
end
