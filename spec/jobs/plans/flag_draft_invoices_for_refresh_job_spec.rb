# frozen_string_literal: true

require "rails_helper"

RSpec.describe Plans::FlagDraftInvoicesForRefreshJob do
  let(:plan) { create(:plan) }

  before { allow(Plans::FlagDraftInvoicesForRefreshService).to receive(:call!) }

  it "flags the plan's draft invoices" do
    described_class.perform_now(plan.id)

    expect(Plans::FlagDraftInvoicesForRefreshService).to have_received(:call!).with(plan:)
  end

  it "does nothing when the plan no longer exists" do
    described_class.perform_now(SecureRandom.uuid)

    expect(Plans::FlagDraftInvoicesForRefreshService).not_to have_received(:call!)
  end

  [ActiveRecord::LockWaitTimeout, ActiveRecord::QueryCanceled, ActiveRecord::Deadlocked].each do |error|
    it "retries on #{error}" do
      allow(Plans::FlagDraftInvoicesForRefreshService).to receive(:call!).and_raise(error)

      expect { described_class.perform_now(plan.id) }.to have_enqueued_job(described_class).with(plan.id)
    end
  end

  it "releases its uniqueness lock when it starts executing" do
    expect(described_class.lock_strategy_class).to eq(ActiveJob::Uniqueness::Strategies::UntilExecuting)
  end

  it "keeps its uniqueness lock for 5 minutes at most" do
    expect(described_class.lock_options[:lock_ttl]).to eq(5.minutes)
  end
end
