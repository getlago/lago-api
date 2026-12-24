# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      class CommitJob < ApplicationJob
        queue_as "providers"

        unique :until_executed, on_conflict: :log

        # Once the retries run out, the error is raised again so the job reaches the dead set, where it is retried
        # by hand. The uniqueness lock is released here because until_executed only releases it after a run that did
        # not raise.
        GIVE_UP = ->(job, error) do
          job.lock_strategy.unlock(resource: job.lock_key)
          raise error
        end

        retry_on BaseService::ThrottlingError, wait: :polynomially_longer, attempts: 25, &GIVE_UP
        retry_on BaseLockService::FailedToAcquireLock, wait: :polynomially_longer, attempts: 6, &GIVE_UP
        retry_on CommitPendingError, TransientError, wait: :polynomially_longer, attempts: 6, &GIVE_UP

        def perform(invoice)
          CommitService.call!(invoice:)
        end
      end
    end
  end
end
