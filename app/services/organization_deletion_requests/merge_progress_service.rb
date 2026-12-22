# frozen_string_literal: true

module OrganizationDeletionRequests
  # Adds the rows a purge step or a ClickHouse sweep deleted to the request, with the versions cursors it moved and the
  # attributes it sets. Under the row lock and on a fresh copy: a sweep of the sandbox can write its counts while a run
  # purges the production, and a merge into a stale copy would drop them.
  class MergeProgressService < BaseService
    Result = BaseResult[:deletion_request]

    def initialize(deletion_request:, deleted_counts: {}, versions_cursors: {}, attributes: {})
      @deletion_request = deletion_request
      @deleted_counts = deleted_counts.to_h
      @versions_cursors = versions_cursors
      @attributes = attributes
      super
    end

    def call
      deletion_request.with_lock do
        deletion_request.update!(
          **attributes,
          deleted_counts: deletion_request.deleted_counts.merge(deleted_counts) { |_, previous, deleted| previous + deleted },
          versions_cursors: deletion_request.versions_cursors.merge(versions_cursors)
        )
      end

      result.deletion_request = deletion_request
      result
    end

    private

    attr_reader :deletion_request, :deleted_counts, :versions_cursors, :attributes
  end
end
