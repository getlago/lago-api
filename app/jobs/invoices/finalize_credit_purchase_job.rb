# frozen_string_literal: true

module Invoices
  class FinalizeCreditPurchaseJob < ApplicationJob
    queue_as "high_priority"

    unique :until_executed, on_conflict: :log

    retry_on BaseLockService::FailedToAcquireLock, ActiveRecord::StaleObjectError, ActiveRecord::Deadlocked,
      attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay
    retry_on Sequenced::SequenceError, wait: :polynomially_longer, attempts: 15, jitter: 0.75

    def perform(invoice)
      Invoices::FinalizeCreditPurchaseService.call!(invoice:)
    end
  end
end
