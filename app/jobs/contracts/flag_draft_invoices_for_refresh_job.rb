# frozen_string_literal: true

module Contracts
  class FlagDraftInvoicesForRefreshJob < ApplicationJob
    queue_as :default

    # :until_executing, not :until_executed: a tax change committed while a run is in progress must
    # enqueue a new run, otherwise a draft flagged and refreshed early in the run would miss it.
    # A short TTL bounds how long a lock that was never released drops later enqueues for the contract.
    unique :until_executing, on_conflict: :log, lock_ttl: 5.minutes

    # The tax change has already committed, so a failed run would leave drafts unflagged until
    # finalization. The UPDATE waits on the row lock of a refresh in progress and is idempotent.
    retry_on ActiveRecord::LockWaitTimeout, ActiveRecord::QueryCanceled, ActiveRecord::Deadlocked,
      wait: :polynomially_longer, attempts: 10

    def perform(contract_id)
      contract = Contract.find_by(id: contract_id)
      return unless contract

      Contracts::FlagDraftInvoicesForRefreshService.call!(contract:)
    end
  end
end
