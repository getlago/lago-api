# frozen_string_literal: true

module Organizations
  # Purges ClickHouse again once organizations are deleted, for the rows that landed there during their purge. What it
  # deletes is added to the deletion request, and a failure it cannot get past, such as deletes ClickHouse has still not
  # applied CLICKHOUSE_STEP_LIMIT after the sweep started, is sent to CS. Once done, it enqueues the next sweep of
  # `next_sweep_waits`. It deletes only the organizations of its request: the production, and the sandbox, whose id the
  # request keeps in `versions_cursors`.
  class PurgeClickhouseJob < ApplicationJob
    queue_as :long_running

    # One run at a time per organization: a sweep enqueued again by hand while one waits or runs is dropped, so two never
    # issue the same deletes. A run enqueues its next check or sweep with a delay, after its own run ends.
    unique :until_and_while_executing, on_conflict: :log

    retry_on Organizations::PurgeClickhouseService::TemporaryError, wait: :polynomially_longer, attempts: 6 do |job, error|
      organization_ids, deletion_request_id = job.arguments
      deletion_request = OrganizationDeletionRequest.find_by(id: deletion_request_id)
      record_failure(deletion_request, organization_ids, error) if deletion_request
      raise error
    end

    def self.record_failure(deletion_request, organization_ids, error)
      OrganizationDeletionRequests::RecordSweepFailureService.call!(
        deletion_request:, organization_id: Array.wrap(organization_ids).first, error:
      )
    end

    # `started_at`, in epoch seconds, is when this sweep first ran, carried by its checks.
    def perform(organization_ids, deletion_request_id, next_sweep_waits = [], started_at = nil)
      organization_ids = Array.wrap(organization_ids)
      deletion_request = OrganizationDeletionRequest.find_by(id: deletion_request_id)
      unless deletion_request
        Rails.logger.warn("ClickHouse sweep of #{organization_ids.join(", ")}: deletion request #{deletion_request_id} not found")
        return
      end

      unknown_ids = organization_ids - [deletion_request.organization_id, *deletion_request.versions_cursors.keys]
      raise ArgumentError, "organizations #{unknown_ids.join(", ")} are not those of deletion request #{deletion_request.id}" if unknown_ids.any?

      sweep(deletion_request, organization_ids, next_sweep_waits, started_at || Time.current.to_i)
    end

    # The organizations alone: the sweeps of one deletion are never queued side by side.
    def lock_key_arguments
      [Array.wrap(arguments.first), arguments.second]
    end

    private

    def sweep(deletion_request, organization_ids, next_sweep_waits, started_at)
      result = Organizations::PurgeClickhouseService.call!(
        organization_ids:,
        time_budget: OrganizationDeletionRequests::PurgeService::CLICKHOUSE_WAIT
      )
      record_counts(deletion_request, organization_ids, result.deleted_counts)

      if result.finished
        if next_sweep_waits.any?
          wait, *later = next_sweep_waits
          self.class.set(wait: wait.seconds).perform_later(organization_ids, deletion_request.id, later)
        end
      elsif Time.current.to_i >= started_at + OrganizationDeletionRequests::PurgeService::CLICKHOUSE_STEP_LIMIT.to_i
        raise Organizations::PurgeClickhouseService::Error,
          "deletes still running #{OrganizationDeletionRequests::PurgeService::CLICKHOUSE_STEP_LIMIT.inspect} after the sweep started"
      else
        self.class.set(wait: OrganizationDeletionRequests::PurgeService::CLICKHOUSE_RECHECK_DELAY)
          .perform_later(organization_ids, deletion_request.id, next_sweep_waits, started_at)
      end
    rescue Organizations::PurgeClickhouseService::TemporaryError => e
      record_counts(deletion_request, organization_ids, e.deleted_counts)
      raise
    rescue Organizations::PurgeClickhouseService::Error => e
      record_counts(deletion_request, organization_ids, e.deleted_counts)
      self.class.record_failure(deletion_request, organization_ids, e)
      raise
    rescue => e # Any other error must not leave the rows unnoticed either.
      self.class.record_failure(deletion_request, organization_ids, e)
      raise
    end

    def record_counts(deletion_request, organization_ids, deleted_counts)
      return if deleted_counts.blank?

      Rails.logger.info("Organizations #{organization_ids.join(", ")}: ClickHouse sweep #{deleted_counts.to_json}")
      OrganizationDeletionRequests::MergeProgressService.call!(deletion_request:, deleted_counts:)
    end
  end
end
