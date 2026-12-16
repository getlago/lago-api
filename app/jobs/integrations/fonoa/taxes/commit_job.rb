# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      class CommitJob < ApplicationJob
        queue_as "providers"

        unique :until_executed, on_conflict: :log

        # Once the retries run out, the invoice stays finalized and carries the error, and the error is raised again
        # so the job reaches the dead set and the error tracker. The uniqueness lock is released here because
        # until_executed only releases it after a run that did not raise.
        GIVE_UP = ->(job, error) do
          Invoices::ProviderTaxes::RecordTaxErrorService.call!(
            invoice: job.arguments.first,
            code: CommitService::COMMIT_FAILED,
            message: error.message
          )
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
