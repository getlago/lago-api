# frozen_string_literal: true

module Plans
  class FlagDraftInvoicesForRefreshJob < ApplicationJob
    queue_as :default

    # :until_executing, not :until_executed: a plan write committed while a run is in progress must
    # enqueue a new run, otherwise a draft flagged and refreshed early in the run would miss that write.
    # The lock only dedupes enqueues while the job waits in the queue. A short TTL bounds how long a
    # lock that was never released (job dead before it could unlock) drops later enqueues for the plan.
    unique :until_executing, on_conflict: :log, lock_ttl: 5.minutes

    # The plan write has already committed, so a failed run would leave drafts unflagged until
    # finalization. The UPDATE waits on the row lock of a refresh in progress and is idempotent.
    retry_on ActiveRecord::LockWaitTimeout, ActiveRecord::QueryCanceled, ActiveRecord::Deadlocked,
      wait: :polynomially_longer, attempts: 10

    def perform(plan_id)
      plan = Plan.find_by(id: plan_id)
      return unless plan

      Plans::FlagDraftInvoicesForRefreshService.call!(plan:)
    end
  end
end
