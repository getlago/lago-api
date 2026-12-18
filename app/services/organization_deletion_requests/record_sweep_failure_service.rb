# frozen_string_literal: true

module OrganizationDeletionRequests
  # Tells CS that a ClickHouse sweep gave up, as rows of the organization may remain there. Only a purged request keeps
  # the error: the sweep of a sandbox runs an hour after its deletion, often while the request still purges the
  # production, or after it failed, and its error must not replace theirs. The alert then names the error class.
  class RecordSweepFailureService < BaseService
    Result = BaseResult

    def initialize(deletion_request:, organization_id:, error:)
      @deletion_request = deletion_request
      @organization_id = organization_id
      @error = error
      super
    end

    def call
      purged = deletion_request.with_lock do
        deletion_request.update!(last_error:) if deletion_request.purged?
        deletion_request.purged?
      end

      error_class = purged ? nil : error.class.name
      NotifyJob.perform_later(deletion_request.id, "clickhouse_sweep_failed", organization_id, error_class)
      result
    end

    private

    attr_reader :deletion_request, :organization_id, :error

    # Only the message of a ClickHouse purge error, which names a class, a ClickHouse code or a mutation.
    def last_error
      details = {"class" => error.class.name}
      details["message"] = error.message if error.is_a?(Organizations::PurgeClickhouseService::Error)
      details
    end
  end
end
