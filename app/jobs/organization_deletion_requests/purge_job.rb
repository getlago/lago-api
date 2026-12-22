# frozen_string_literal: true

module OrganizationDeletionRequests
  class PurgeJob < ApplicationJob
    queue_as :long_running

    # Released when the run starts, so the run can enqueue the next one. Two runs never overlap: the clock restarts a
    # purging request only once it has been left untouched far longer than a run lasts.
    unique :until_executing, on_conflict: :log

    def perform(deletion_request_id)
      deletion_request = OrganizationDeletionRequest.find_by(id: deletion_request_id)
      return unless deletion_request

      result = OrganizationDeletionRequests::PurgeService.call!(deletion_request:)
      return unless result.resume

      # Waiting on ClickHouse: the next run checks again later rather than holding this thread.
      job = result.resume_after ? self.class.set(wait: result.resume_after) : self.class
      job.perform_later(deletion_request_id)
    end
  end
end
