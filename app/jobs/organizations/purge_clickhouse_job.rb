# frozen_string_literal: true

module Organizations
  # Purges ClickHouse again once organizations are deleted, for the rows that landed there during their purge. What it
  # deletes is added to the deletion request, and a failure it cannot get past is recorded on the request and sent to
  # CS, as the request already reads purged. Once done, it enqueues the next sweep of `next_sweep_waits`.
  class PurgeClickhouseJob < ApplicationJob
    queue_as :long_running

    # One run at a time per organization: a sweep enqueued again by hand while one waits or runs is dropped, so two never
    # issue the same deletes. A run enqueues its next check or sweep with a delay, after its own run ends.
    unique :until_and_while_executing, on_conflict: :log

    retry_on Organizations::PurgeClickhouseService::TemporaryError, wait: :polynomially_longer, attempts: 6 do |job, error|
      record_failure(job.arguments, error)
      raise error
    end

    def self.record_counts(deletion_request_id, organization_ids, deleted_counts)
      return if deleted_counts.blank?

      Rails.logger.info("Organizations #{organization_ids.join(", ")}: ClickHouse sweep #{deleted_counts.to_json}")
      deletion_request = OrganizationDeletionRequest.find_by(id: deletion_request_id)
      deletion_request&.with_lock do
        deletion_request.update!(deleted_counts: deletion_request.deleted_counts.merge(deleted_counts) { |_, previous, deleted| previous + deleted })
      end
    end

    # Only the message of a ClickHouse purge error, which names a class, a ClickHouse code or a mutation.
    def self.record_failure((organization_ids, deletion_request_id), error)
      deletion_request = OrganizationDeletionRequest.find_by(id: deletion_request_id)
      return unless deletion_request

      last_error = {"class" => error.class.name}
      last_error["message"] = error.message if error.is_a?(Organizations::PurgeClickhouseService::Error)
      deletion_request.update!(last_error:)
      OrganizationDeletionRequests::NotifyJob.perform_later(deletion_request.id, "clickhouse_sweep_failed", organization_ids.first)
    end

    def perform(organization_ids, deletion_request_id, next_sweep_waits = [])
      result = Organizations::PurgeClickhouseService.call!(
        organization_ids:,
        time_budget: OrganizationDeletionRequests::PurgeService::CLICKHOUSE_WAIT
      )
      self.class.record_counts(deletion_request_id, organization_ids, result.deleted_counts)

      if !result.finished
        self.class.set(wait: OrganizationDeletionRequests::PurgeService::CLICKHOUSE_RECHECK_DELAY)
          .perform_later(organization_ids, deletion_request_id, next_sweep_waits)
      elsif next_sweep_waits.any?
        wait, *later = next_sweep_waits
        self.class.set(wait: wait.seconds).perform_later(organization_ids, deletion_request_id, later)
      end
    rescue Organizations::PurgeClickhouseService::TemporaryError => e
      self.class.record_counts(deletion_request_id, organization_ids, e.deleted_counts)
      raise
    rescue Organizations::PurgeClickhouseService::Error => e
      self.class.record_counts(deletion_request_id, organization_ids, e.deleted_counts)
      self.class.record_failure([organization_ids, deletion_request_id], e)
      raise
    rescue => e # Any other error must not leave the rows unnoticed either.
      self.class.record_failure([organization_ids, deletion_request_id], e)
      raise
    end

    # The organizations alone: the sweeps of one deletion are never queued side by side.
    def lock_key_arguments
      arguments.first(2)
    end
  end
end
