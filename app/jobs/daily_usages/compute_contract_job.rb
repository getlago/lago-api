# frozen_string_literal: true

module DailyUsages
  class ComputeContractJob < ApplicationJob
    queue_as do
      if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_ANALYTICS"])
        :analytics
      else
        :low_priority
      end
    end

    retry_on ActiveRecord::ActiveRecordError, wait: :polynomially_longer, attempts: 6
    retry_on BaseLockService::FailedToAcquireLock, attempts: MAX_LOCK_RETRY_ATTEMPTS, wait: random_lock_retry_delay
    unique :until_and_while_executing,
      on_conflict: :log,
      lock_ttl: 3.hours,
      runtime_lock_ttl: 30.minutes

    def perform(contract, timestamp:)
      DailyUsages::ComputeContractService.call!(contract:, timestamp:)
    end

    # Keyed on the UTC hour of the run, which no timezone edit moves: the contract's cards can each
    # be on their own day, and the service dedups each card's day.
    def lock_key_arguments
      contract = arguments[0]
      timestamp = arguments[1][:timestamp]
      [contract.id, timestamp.utc.beginning_of_hour]
    end
  end
end
