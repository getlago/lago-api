# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::FlagDraftInvoicesForRefreshJob do
  let(:contract) { create(:contract) }

  before { allow(Contracts::FlagDraftInvoicesForRefreshService).to receive(:call!) }

  it "flags the contract's draft invoices" do
    described_class.perform_now(contract.id)

    expect(Contracts::FlagDraftInvoicesForRefreshService).to have_received(:call!).with(contract:)
  end

  it "does nothing when the contract no longer exists" do
    described_class.perform_now(SecureRandom.uuid)

    expect(Contracts::FlagDraftInvoicesForRefreshService).not_to have_received(:call!)
  end

  [ActiveRecord::LockWaitTimeout, ActiveRecord::QueryCanceled, ActiveRecord::Deadlocked].each do |error|
    it "retries on #{error}" do
      allow(Contracts::FlagDraftInvoicesForRefreshService).to receive(:call!).and_raise(error)

      expect { described_class.perform_now(contract.id) }.to have_enqueued_job(described_class).with(contract.id)
    end
  end

  it "releases its uniqueness lock when it starts executing" do
    expect(described_class.lock_strategy_class).to eq(ActiveJob::Uniqueness::Strategies::UntilExecuting)
  end

  it "keeps its uniqueness lock for 5 minutes at most" do
    expect(described_class.lock_options[:lock_ttl]).to eq(5.minutes)
  end
end
