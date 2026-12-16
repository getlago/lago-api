# frozen_string_literal: true

module Organizations
  # Purges ClickHouse again once organizations are deleted, for the rows that landed there during their purge. What it
  # deletes is added to the deletion request, and a failure it cannot get past is recorded on the request and sent to
  # CS, as the request already reads purged.
  class PurgeClickhouseJob < ApplicationJob
    queue_as :long_running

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

    # The error's message names only a class, a ClickHouse code or a mutation.
    def self.record_failure((organization_ids, deletion_request_id), error)
      deletion_request = OrganizationDeletionRequest.find_by(id: deletion_request_id)
      return unless deletion_request

      deletion_request.update!(last_error: {"class" => error.class.name, "message" => error.message})
      OrganizationDeletionRequests::NotifyJob.perform_later(deletion_request.id, "clickhouse_sweep_failed", organization_ids.first)
    end

    def perform(organization_ids, deletion_request_id)
      result = Organizations::PurgeClickhouseService.call!(
        organization_ids:,
        time_budget: OrganizationDeletionRequests::PurgeService::CLICKHOUSE_WAIT
      )
      self.class.record_counts(deletion_request_id, organization_ids, result.deleted_counts)
      return if result.finished

      self.class.set(wait: OrganizationDeletionRequests::PurgeService::CLICKHOUSE_RECHECK_DELAY)
        .perform_later(organization_ids, deletion_request_id)
    rescue Organizations::PurgeClickhouseService::TemporaryError => e
      self.class.record_counts(deletion_request_id, organization_ids, e.deleted_counts)
      raise
    rescue Organizations::PurgeClickhouseService::Error => e
      self.class.record_counts(deletion_request_id, organization_ids, e.deleted_counts)
      self.class.record_failure([organization_ids, deletion_request_id], e)
      raise
    end
  end
end
