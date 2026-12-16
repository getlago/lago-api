# frozen_string_literal: true

module Integrations
  module Aggregator
    module Invoices
      class VoidJob < ApplicationJob
        include ConcurrencyThrottlable

        queue_as "integrations"

        unique :until_executed, on_conflict: :log

        # NOTE: A void is safe to send again: the action returns an invoice already voided without voiding it twice.
        #       A timeout waits past Nango's 5-minute action timeout, so the retry does not race a void still running.
        #       Once the retries run out, the error webhook is sent and the lock released, as for a discarded run.
        retry_on LagoHttpClient::HttpError, wait: :polynomially_longer, attempts: 5 do |job, _error|
          job.give_up
        end
        retry_on Net::ReadTimeout, wait: 6.minutes, attempts: 6 do |job, _error|
          job.give_up
        end
        # NOTE: until_executed releases the lock in after_perform, which a discarded run skips.
        discard_on BaseService::NonRetryableFailure do |job, _error|
          job.lock_strategy.unlock(resource: job.lock_key)
        end

        def perform(invoice:)
          Integrations::Aggregator::Invoices::VoidService.call!(invoice:)
        end

        def give_up
          Integrations::Aggregator::Invoices::VoidService.new(invoice: arguments.first[:invoice]).deliver_void_failed_webhook
          lock_strategy.unlock(resource: lock_key)
        end
      end
    end
  end
end
