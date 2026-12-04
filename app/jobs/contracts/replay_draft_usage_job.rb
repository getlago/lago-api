# frozen_string_literal: true

module Contracts
  class ReplayDraftUsageJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_EVENTS"])
        :events
      else
        :default
      end
    end

    # The only path that bills this usage. A retry reads again from the start, and the dedup
    # skips what is already billed.
    retry_on BaseLockService::FailedToAcquireLock, ActiveRecord::StaleObjectError, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay
    retry_on Sequenced::SequenceError, wait: :polynomially_longer, attempts: 15, jitter: 0.75
    retry_on BaseService::ThrottlingError, Events::Stores::Clickhouse::MemoryLimitError, wait: :polynomially_longer, attempts: 25

    unique :until_executed, on_conflict: :log

    def perform(contract, published_at)
      Contracts::ReplayDraftUsageService.call!(contract:, published_at:)
    end
  end
end
