# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::PurgeOrganizationsJob do
  let(:due) { create(:organization_deletion_request, purge_at: 1.minute.ago) }
  let(:not_due) { create(:organization_deletion_request, purge_at: 1.minute.from_now) }
  let(:stalled) { create(:organization_deletion_request, status: :purging, purge_at: 2.days.ago, updated_at: 61.minutes.ago) }
  let(:running) { create(:organization_deletion_request, status: :purging, purge_at: 2.days.ago, updated_at: 5.minutes.ago) }
  let(:failed) { create(:organization_deletion_request, status: :failed, purge_at: 2.days.ago) }
  let(:purged) { create(:organization_deletion_request, status: :purged, purge_at: 2.days.ago) }

  before { [due, not_due, stalled, running, failed, purged] }

  it "enqueues a purge for each due pending request and each stalled purging one" do
    described_class.perform_now

    expect(OrganizationDeletionRequests::PurgeJob).to have_been_enqueued.with(due.id)
    expect(OrganizationDeletionRequests::PurgeJob).to have_been_enqueued.with(stalled.id)
    expect(OrganizationDeletionRequests::PurgeJob).to have_been_enqueued.exactly(2).times
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [] }
  end
end
