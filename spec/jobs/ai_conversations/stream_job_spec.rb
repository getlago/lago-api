# frozen_string_literal: true

require "rails_helper"

RSpec.describe AiConversations::StreamJob do
  let(:ai_conversation) { create(:ai_conversation) }
  let(:message) { Faker::Lorem.word }

  before do
    allow(AiConversations::StreamService).to receive(:call)
  end

  it "calls the service" do
    described_class.perform_now(ai_conversation:, message:)

    expect(AiConversations::StreamService).to have_received(:call).with(ai_conversation:, message:)
  end

  describe "uniqueness" do
    let(:locks) { {} }
    let(:lock_manager) { instance_double(ActiveJob::Uniqueness::LockManager) }

    # The locks are disabled in the test environment.
    before do
      allow(ActiveJob::Uniqueness).to receive(:lock_manager).and_return(lock_manager)
      allow(lock_manager).to receive(:lock) { |resource, ttl| locks.key?(resource) ? false : locks[resource] = ttl }
      allow(lock_manager).to receive(:delete_lock) { |resource| locks.delete(resource) }

      described_class.perform_later(ai_conversation:, message: "first")
    end

    it "refuses another message of the same conversation" do
      expect { described_class.perform_later(ai_conversation:, message: "second") }
        .to raise_error(ActiveJob::Uniqueness::JobNotUnique)
      expect(described_class).to have_been_enqueued.once
    end

    it "accepts a message of another conversation" do
      described_class.perform_later(ai_conversation: create(:ai_conversation), message: "second")

      expect(described_class).to have_been_enqueued.twice
    end

    it "accepts another message once the answer has ended" do
      perform_enqueued_jobs
      described_class.perform_later(ai_conversation:, message: "second")

      expect(described_class).to have_been_enqueued.with(ai_conversation:, message: "second")
    end

    it "frees the conversation after 15 minutes when the job is lost" do
      expect(locks.values).to eq([15.minutes.in_milliseconds])
    end
  end
end
