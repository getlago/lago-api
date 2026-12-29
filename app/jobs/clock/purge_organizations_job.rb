# frozen_string_literal: true

module Clock
  # Starts the purge of the deletion requests whose `purge_at` has passed, held ones included, and restarts a purge
  # whose run was lost, such as in a crash: a running purge touches its request every few minutes.
  class PurgeOrganizationsJob < ClockJob
    unique :until_executed, on_conflict: :log

    STALLED_AFTER = 1.hour

    def perform
      due = OrganizationDeletionRequest.pending.where(purge_at: ..Time.current).order(:purge_at).ids
      stalled = OrganizationDeletionRequest.purging.where(updated_at: ...STALLED_AFTER.ago).order(:updated_at).ids

      (due + stalled).each { OrganizationDeletionRequests::PurgeJob.perform_later(it) }
    end
  end
end
