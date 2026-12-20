# frozen_string_literal: true

require "rails_helper"

RSpec.describe CreditNotes::PublishFinalizedDraftService do
  subject(:publish) { described_class.call!(credit_note:) }

  let(:credit_note) { create(:credit_note, status: :finalized) }

  before { create(:webhook_endpoint, organization: credit_note.organization) }

  it "publishes the issued credit note and schedules its documents once" do
    expect { publish }.to have_enqueued_job(SendWebhookJob).with("credit_note.created", credit_note).once
      .and have_enqueued_job(CreditNotes::GenerateDocumentsJob).with(credit_note).once
      .and have_enqueued_job(SegmentTrackJob).with(hash_including(event: "credit_note_issued")).once
    expect(Utils::ActivityLog).to have_produced("credit_note.created").with(credit_note)
  end
end
