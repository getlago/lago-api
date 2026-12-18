# frozen_string_literal: true

module Organizations
  # Deletes every row of an organization from PostgreSQL, in SQL so that soft-deleted rows go too and no callback fires.
  # Each batch commits on its own and costs the same whatever the organization's size, so a run can stop at any time.
  # `on_purged` gets this call's `deleted_counts` in the transaction that deletes the organization row.
  class PurgeService < BaseService
    Result = BaseResult[:finished, :deleted_counts, :versions_cursor]

    LOCK_TIMEOUT = "5s"
    STATEMENT_TIMEOUT = "2min"

    # The ids of `versions` read per statement by the sweep, and swept again below its end.
    VERSIONS_CHUNK = 50_000

    # versions_cursor: where the sweep of `versions` stopped in a previous run, as returned in `result.versions_cursor`.
    def initialize(organization:, time_budget:, batch_size: nil, versions_cursor: 0, on_purged: nil)
      @organization = organization
      @time_budget = time_budget
      @versions_cursor = versions_cursor.to_i
      @batch_size_override = batch_size && Integer(batch_size)
      @on_purged = on_purged
      super
    end

    def call
      return result.not_found_failure!(resource: "organization") unless organization
      # Only an organization closed by a deletion request, which closes its sandbox along with it.
      return result.forbidden_failure!(code: "organization_not_pending_deletion") unless organization.pending_deletion?
      # Every batch must commit on its own: a SET LOCAL would outlive it, and the tombstones of the deferred
      # `record_deletion()` triggers would be written after the organization row is gone. Not `transaction_open?`: the
      # transaction of a test fixture cannot be joined.
      raise ArgumentError, "must not be called inside a transaction" if connection.current_transaction.joinable?
      raise ArgumentError, "batch_size must be at least 1" if batch_size_override && batch_size_override < 1
      # The sandbox references its production, and is purged first.
      return result.forbidden_failure!(code: "sandbox_not_purged") if Organization.exists?(production_organization_id: organization.id)

      # A session lock: two runs would each stop at the other's last batch and delete a parent too early.
      Organization.with_advisory_lock!("organization_purge_#{organization.id}", timeout_seconds: 0) { purge }
      result
    rescue WithAdvisoryLock::FailedToAcquireLock
      result.conflict_failure!(code: "purge_in_progress")
    end

    private

    attr_reader :organization, :time_budget, :batch_size_override, :versions_cursor, :on_purged, :deadline

    # Returns whether the organization is gone.
    def purge
      @deadline = monotonic_now + time_budget.to_f
      result.finished = false
      result.deleted_counts = Hash.new(0)
      result.versions_cursor = versions_cursor

      loop do
        plan.tables.each do |table|
          return false unless purge_table(table)
        end

        # A row written during the pass, such as a tombstone of a deferred trigger, starts another one.
        rows_left = plan.tables.any? do |table|
          return false if out_of_time?

          remaining?(table)
        end
        break unless rows_left
      end

      return false unless purge_detached_versions
      return false if out_of_time?

      purge_attachments(Purge::ROOT, [organization.id])

      delete_organization
      result.finished = true
    end

    def plan
      @plan ||= Purge::Plan.new(connection:)
    end

    def connection
      ActiveRecord::Base.connection
    end

    # Returns false once the time budget is spent, with the table not finished.
    def purge_table(table)
      size = batch_size(table)

      loop do
        return false if out_of_time?
        # A batch also comes up short when another job deleted rows it picked, such as the cleanup of old webhooks.
        break if delete_batch(table, size) < size && !remaining?(table)
      end

      true
    end

    # Returns the number of rows the batch picked: fewer than `size` once the table is empty.
    def delete_batch(table, size)
      return delete_rows(table, size) if plan.self_references(table).empty? && plan.attachment_types(table).empty?

      ids = in_batch_transaction do
        connection.select_values(<<~SQL, "Organizations::Purge", [organization.id])
          SELECT id FROM #{quoted(table)} WHERE #{plan.scope(table)} LIMIT #{size}
        SQL
      end
      return 0 if ids.empty?

      purge_attachments(table, ids)

      in_batch_transaction do
        clear_self_references(table, ids)
        deleted = connection.select_values(<<~SQL, "Organizations::Purge")
          DELETE FROM #{quoted(table)} WHERE id IN (#{quoted_list(ids)}) RETURNING id
        SQL
        delete_versions(table, deleted)
        count(table, deleted.size)
      end

      ids.size
    end

    def delete_rows(table, size)
      key = plan.key(table).map { connection.quote_column_name(it) }.join(", ")

      deleted = in_batch_transaction do
        ids = connection.select_values(<<~SQL, "Organizations::Purge", [organization.id])
          DELETE FROM #{quoted(table)}
          WHERE (#{key}) IN (SELECT #{key} FROM #{quoted(table)} WHERE #{plan.scope(table)} LIMIT #{size})
          RETURNING id
        SQL
        delete_versions(table, ids)
        ids.size
      end

      count(table, deleted)
      deleted
    end

    # A row that a later batch deletes may still reference a row of this one. The rows are read through the column's
    # index and filtered on the organization once materialized: a filter outside lets the planner walk all its rows.
    def clear_self_references(table, ids)
      plan.self_references(table).each do |column|
        column = connection.quote_column_name(column)

        # The rows are deleted later, so `updated_at` is left as it is.
        connection.exec_update(<<~SQL, "Organizations::Purge", [organization.id])
          WITH referencing AS MATERIALIZED (SELECT * FROM #{quoted(table)} WHERE #{column} IN (#{quoted_list(ids)}))
          UPDATE #{quoted(table)} SET #{column} = NULL WHERE id IN (SELECT id FROM referencing WHERE #{plan.scope(table)})
        SQL
      end
    end

    def delete_organization
      in_batch_transaction do
        delete_versions(Purge::ROOT, [organization.id])
        connection.exec_delete("DELETE FROM organizations WHERE id = $1", "Organizations::Purge", [organization.id])
        on_purged&.call(result.deleted_counts)
      end
    end

    def delete_versions(table, ids)
      return if ids.empty?

      types = plan.version_types(table)
      return if types.empty?

      item_ids = ids.map { connection.quote(it.to_s) }.join(", ")
      count("versions", connection.exec_delete(<<~SQL, "Organizations::Purge"))
        DELETE FROM versions WHERE item_type IN (#{quoted_list(types)}) AND item_id IN (#{item_ids})
      SQL
    end

    # A `destroy` version outlives its row, and its snapshot is the only link left to the organization. Returns false
    # once the time budget is spent.
    def purge_detached_versions
      cursor = versions_cursor

      loop do
        deleted = 0
        last_id = max_version_id

        while cursor < last_id
          return false if out_of_time?

          upper = [cursor + VERSIONS_CHUNK, last_id].min
          deleted += sweep_versions(cursor, upper)
          cursor = result.versions_cursor = upper
        end

        # Ids are handed out before commit, so a version committed late can land below the cursor.
        return false if out_of_time?

        deleted += sweep_versions([cursor - VERSIONS_CHUNK, 0].max, cursor)
        # Other organizations keep writing versions: the sweep ends on a pass that finds none of this one.
        return true if deleted.zero?
      end
    end

    # A `create` version written before its table had `organization_id` does not name the organization: every version
    # of a matched item goes.
    def sweep_versions(lower, upper)
      deleted = in_batch_transaction do
        connection.exec_delete(<<~SQL, "Organizations::Purge", [organization.id, lower, upper])
          DELETE FROM versions
          WHERE (item_type, item_id) IN (
            SELECT item_type, item_id FROM versions
            WHERE id > $2 AND id <= $3
              AND (object ->> 'organization_id' = $1 OR object_changes -> 'organization_id' ->> 1 = $1)
          )
        SQL
      end
      count("versions", deleted)
      deleted
    end

    def max_version_id
      in_batch_transaction { connection.select_value("SELECT max(id) FROM versions").to_i }
    end

    # Files go first, outside the transaction: a run stopped before the owner rows are deleted finds their attachments
    # again, and deleting a file twice is a no-op.
    def purge_attachments(table, record_ids)
      types = plan.attachment_types(table)
      return if types.empty?

      attachments, blobs = in_batch_transaction do
        attachments = connection.select_rows(<<~SQL, "Organizations::Purge")
          SELECT id, blob_id FROM active_storage_attachments
          WHERE record_type IN (#{quoted_list(types)}) AND record_id IN (#{quoted_list(record_ids)})
        SQL
        next [[], []] if attachments.empty?

        attachment_ids, blob_ids = attachments.transpose
        shared = ActiveStorage::Attachment.where(blob_id: blob_ids).where.not(id: attachment_ids).distinct.pluck(:blob_id)
        [attachments, ActiveStorage::Blob.where(id: blob_ids - shared).to_a]
      end
      return if attachments.empty?

      attachment_ids = attachments.map(&:first)
      blobs.each(&:delete)

      in_batch_transaction do
        connection.exec_delete(<<~SQL, "Organizations::Purge")
          DELETE FROM active_storage_attachments WHERE id IN (#{quoted_list(attachment_ids)})
        SQL
        blobs.each(&:destroy!)
      end
      count("active_storage_attachments", attachment_ids.size)
      count("active_storage_blobs", blobs.size)
    end

    def remaining?(table)
      in_batch_transaction do
        connection.select_value(<<~SQL, "Organizations::Purge", [organization.id]).present?
          SELECT 1 FROM #{quoted(table)} WHERE #{plan.scope(table)} LIMIT 1
        SQL
      end
    end

    def in_batch_transaction(&)
      connection.transaction(requires_new: true) do
        connection.execute("SET LOCAL lock_timeout = #{connection.quote(LOCK_TIMEOUT)}")
        connection.execute("SET LOCAL statement_timeout = #{connection.quote(STATEMENT_TIMEOUT)}")
        yield
      end
    end

    def count(table, deleted)
      result.deleted_counts[table] += deleted if deleted.positive?
    end

    def batch_size(table)
      batch_size_override || plan.batch_size(table)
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
