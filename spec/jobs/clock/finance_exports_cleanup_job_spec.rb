# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::FinanceExportsCleanupJob do
  subject(:perform_job) { described_class.perform_now }

  let(:expired_export) { create_blob("20261201000000_finance_export.csv", created_at: 8.days.ago) }
  let(:recent_export) { create_blob("20261215000000_finance_export.csv", created_at: 6.days.ago) }
  let(:other_blob) { create_blob("report.csv", created_at: 8.days.ago) }
  # LIKE '%_finance_export.csv' matches it, as `_` matches any character.
  let(:lookalike_blob) { create_blob("reportXfinance_export.csv", created_at: 8.days.ago) }
  let(:attached_export) do
    create_blob("20261201000000_finance_export.csv", created_at: 8.days.ago).tap do |blob|
      ActiveStorage::Attachment.create!(name: "logo", record: create(:organization), blob:)
    end
  end

  before do
    expired_export
    recent_export
    other_blob
    lookalike_blob
    attached_export
  end

  it_behaves_like "a unique job" do
    let(:job_args) { [] }

    before { described_class.unlock! }
    after { described_class.unlock! }
  end

  it "deletes the unattached finance exports whose link has expired, and their files" do
    perform_job

    expect(ActiveStorage::Blob.where(id: [expired_export, recent_export, other_blob, lookalike_blob, attached_export]))
      .to match_array([recent_export, other_blob, lookalike_blob, attached_export])
    expect(expired_export.service.exist?(expired_export.key)).to be(false)
  end

  context "when deleting a file fails" do
    before do
      allow(ActiveStorage::Blob.service).to receive(:delete).and_raise(Errno::ECONNRESET)
    end

    it "keeps its blob for the next run" do
      expect { perform_job }.to raise_error(Errno::ECONNRESET)
      expect(ActiveStorage::Blob.exists?(expired_export.id)).to be(true)
    end
  end

  def create_blob(filename, created_at:)
    ActiveStorage::Blob.create_and_upload!(io: StringIO.new("a,b"), filename:, content_type: "text/csv").tap do |blob|
      blob.update!(created_at:)
    end
  end
end
