# frozen_string_literal: true

module Invoices
  class FinalizeJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_BILLING"])
        :billing
      else
        :invoices
      end
    end

    unique :until_executed, on_conflict: :log, lock_ttl: 12.hours

    retry_on BaseLockService::FailedToAcquireLock, ActiveRecord::StaleObjectError, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay
    retry_on Sequenced::SequenceError, wait: :polynomially_longer, attempts: 15, jitter: 0.75

    def perform(invoice)
      result = Invoices::RefreshDraftAndFinalizeService.call(invoice:)
      error = result.error
      raise error if error.is_a?(BaseService::ValidationFailure) && error.messages[:base]&.include?(RefreshDraftService::FEE_NOT_MATCHED)

      result
    end
  end
end
