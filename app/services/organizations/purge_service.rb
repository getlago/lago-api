# frozen_string_literal: true

module Organizations
  # Deletes every row of an organization from PostgreSQL, table by table in the order of Purge::Plan, then the
  # organization row. Each batch is its own transaction and leaves the foreign keys valid, so the purge stops once
  # `time_budget` is spent and a later call resumes it: finished tables cost one index probe each.
  #
  # It works through SQL, never through models: no callback fires, and soft-deleted rows are deleted too. The
  # `versions` and `active_storage_attachments` rows of the deleted rows go in the same batch, as nothing else ties
  # them to the organization, and the blobs of those attachments are purged by ActiveStorage::PurgeJob after commit.
  class PurgeService < BaseService
    Result = BaseResult[:finished, :deleted_counts]

    LOCK_TIMEOUT = "5s"
    STATEMENT_TIMEOUT = "2min"

    def initialize(organization:, time_budget:, batch_size: nil)
      @organization = organization
      @time_budget = time_budget
      @batch_size = batch_size
      super
    end

    def call
      return result.not_found_failure!(resource: "organization") unless organization
      # The sandbox references its production, and is purged first.
      return result.forbidden_failure!(code: "sandbox_not_purged") if Organization.exists?(production_organization_id: organization.id)

      @deadline = monotonic_now + time_budget.to_f
      result.finished = false
      result.deleted_counts = Hash.new(0)

      loop do
        plan.tables.each do |table|
          return result unless purge_table(table)
        end

        # A row written during the pass, such as a tombstone of a deferred trigger, starts another one.
        break if plan.tables.none? { remaining?(it) }
      end

      delete_organization
      result.finished = true
      result
    end

    private

    attr_reader :organization, :time_budget, :deadline

    def plan
      @plan ||= Purge::Plan.new(connection:)
    end

    def connection
      ActiveRecord::Base.connection
    end

    # Returns false once the time budget is spent, with the table not finished.
    def purge_table(table)
      size = batch_size(table)

      plan.self_references(table).each do |column|
        loop do
          return false if out_of_time?
          break if clear_self_reference(table, column, size) < size
        end
      end

      loop do
        return false if out_of_time?
        break if delete_batch(table, size) < size
      end

      true
    end

    def clear_self_reference(table, column, size)
      column = connection.quote_column_name(column)

      # The rows are deleted right after, so `updated_at` is left as it is.
      in_batch_transaction do
        connection.exec_update(<<~SQL, "Organizations::Purge", [organization.id])
          UPDATE #{quoted(table)} SET #{column} = NULL
          WHERE id IN (SELECT id FROM #{quoted(table)} WHERE #{plan.scope(table)} AND #{column} IS NOT NULL LIMIT #{size})
        SQL
      end
    end

    def delete_batch(table, size)
      key = plan.key(table).map { connection.quote_column_name(it) }.join(", ")

      deleted = in_batch_transaction do
        ids = connection.select_values(<<~SQL, "Organizations::Purge", [organization.id])
          DELETE FROM #{quoted(table)}
          WHERE (#{key}) IN (SELECT #{key} FROM #{quoted(table)} WHERE #{plan.scope(table)} LIMIT #{size})
          RETURNING id
        SQL
        purge_blobs_after_commit(delete_owned_rows(table, ids))
        ids.size
      end

      result.deleted_counts[table] += deleted if deleted.positive?
      deleted
    end

    def delete_organization
      in_batch_transaction do
        purge_blobs_after_commit(delete_owned_rows(Purge::ROOT, [organization.id]))
        connection.exec_delete("DELETE FROM organizations WHERE id = $1", "Organizations::Purge", [organization.id])
      end
    end

    # Deletes the versions and attachments of the deleted rows, returning the blob ids of the attachments.
    def delete_owned_rows(table, ids)
      return [] if ids.empty?

      item_ids = ids.map { connection.quote(it.to_s) }.join(", ")

      if (types = plan.version_types(table)).any?
        connection.exec_delete(<<~SQL, "Organizations::Purge")
          DELETE FROM versions WHERE item_type IN (#{quoted_list(types)}) AND item_id IN (#{item_ids})
        SQL
      end

      types = plan.attachment_types(table)
      return [] if types.empty?

      connection.select_values(<<~SQL, "Organizations::Purge")
        DELETE FROM active_storage_attachments
        WHERE record_type IN (#{quoted_list(types)}) AND record_id IN (#{quoted_list(ids)})
        RETURNING blob_id
      SQL
    end

    # The blob row goes with its file: deleting it here would lose the only key to the S3 object.
    def purge_blobs_after_commit(blob_ids)
      return if blob_ids.empty?

      ActiveRecord.after_all_transactions_commit do
        ApplicationJob.perform_all_later(ActiveStorage::Blob.where(id: blob_ids).map { ActiveStorage::PurgeJob.new(it) })
      end
    end

    def remaining?(table)
      connection.select_value(<<~SQL, "Organizations::Purge", [organization.id]).present?
        SELECT 1 FROM #{quoted(table)} WHERE #{plan.scope(table)} LIMIT 1
      SQL
    end

    def in_batch_transaction(&)
      connection.transaction(requires_new: true) do
        connection.execute("SET LOCAL lock_timeout = #{connection.quote(LOCK_TIMEOUT)}")
        connection.execute("SET LOCAL statement_timeout = #{connection.quote(STATEMENT_TIMEOUT)}")
        yield
      end
    end

    def batch_size(table)
      @batch_size || plan.batch_size(table)
    end

    def quoted(table)
      connection.quote_table_name(table)
    end

    def quoted_list(values)
      values.map { connection.quote(it) }.join(", ")
    end

    def out_of_time?
      monotonic_now >= deadline
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
