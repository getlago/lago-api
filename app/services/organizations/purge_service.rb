# frozen_string_literal: true

module Organizations
  # Deletes every row of an organization from PostgreSQL, table by table in the order of Purge::Plan, then the
  # organization row. Each batch is its own transaction and leaves the foreign keys valid, so the purge stops once
  # `time_budget` is spent and a later call resumes it: finished tables cost one index probe each.
  #
  # It deletes through SQL, never through models: no callback fires, and soft-deleted rows are deleted too. The
  # `versions` rows of the deleted rows go in the same batch, and the versions of rows the app deleted earlier are
  # swept by their snapshot once every table is empty. Attachments go before their owner rows, each file before its
  # rows, so a run stopped in between finds them again.
  class PurgeService < BaseService
    Result = BaseResult[:finished, :deleted_counts]

    LOCK_TIMEOUT = "5s"
    STATEMENT_TIMEOUT = "2min"

    # The ids of `versions` read per statement by the sweep of the versions whose row was deleted before the purge.
    VERSIONS_CHUNK = 50_000

    def initialize(organization:, time_budget:, batch_size: nil)
      @organization = organization
      @time_budget = time_budget
      @batch_size_override = batch_size
      super
    end

    def call
      return result.not_found_failure!(resource: "organization") unless organization
      # Every batch must commit on its own: a SET LOCAL would outlive it, and the tombstones of the deferred
      # `record_deletion()` triggers would be written after the organization row is gone. Not `transaction_open?`: the
      # transaction of a test fixture cannot be joined.
      raise ArgumentError, "must not be called inside a transaction" if connection.current_transaction.joinable?
      # The sandbox references its production, and is purged first.
      return result.forbidden_failure!(code: "sandbox_not_purged") if Organization.exists?(production_organization_id: organization.id)

      # A session lock: two runs would each stop at the other's last batch and delete a parent too early.
      Organization.with_advisory_lock!("organization_purge_#{organization.id}", timeout_seconds: 0) { purge }
      result
    rescue WithAdvisoryLock::FailedToAcquireLock
      result.conflict_failure!(code: "purge_in_progress")
    end

    private

    attr_reader :organization, :time_budget, :batch_size_override, :deadline

    # Returns whether the organization is gone.
    def purge
      @deadline = monotonic_now + time_budget.to_f
      result.finished = false
      result.deleted_counts = Hash.new(0)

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
      return false unless purge_attachments(Purge::ROOT, batch_size(Purge::ROOT))
      return false if out_of_time?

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
      return false unless purge_attachments(table, size)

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
        delete_versions(table, ids)
        ids.size
      end

      count(table, deleted)
      deleted
    end

    def delete_organization
      in_batch_transaction do
        delete_versions(Purge::ROOT, [organization.id])
        connection.exec_delete("DELETE FROM organizations WHERE id = $1", "Organizations::Purge", [organization.id])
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

    # The versions of rows the app deleted before the purge: a `destroy` version outlives its row, and its snapshot is
    # the only link left to the organization. Reads `versions` by id ranges, from where the last run stopped, and takes
    # every version of a matched item along: a `create` version written before its table had `organization_id` does not
    # name the organization.
    def purge_detached_versions
      last_id = in_batch_transaction { connection.select_value("SELECT max(id) FROM versions").to_i }
      cursor = Rails.cache.read(versions_cursor_key).to_i

      while cursor < last_id
        return false if out_of_time?

        upper = [cursor + VERSIONS_CHUNK, last_id].min
        deleted = in_batch_transaction do
          connection.exec_delete(<<~SQL, "Organizations::Purge", [organization.id, cursor, upper])
            DELETE FROM versions
            WHERE (item_type, item_id) IN (
              SELECT item_type, item_id FROM versions
              WHERE id > $2 AND id <= $3
                AND (object ->> 'organization_id' = $1 OR object_changes -> 'organization_id' ->> 1 = $1)
            )
          SQL
        end
        count("versions", deleted)

        cursor = upper
        Rails.cache.write(versions_cursor_key, cursor, expires_in: 30.days)
      end

      true
    end

    # Deletes the attachments of the organization's rows of `table` and their blobs, unless another attachment still
    # holds the blob. The files go first, outside the transaction: a run stopped before the rows are deleted finds the
    # attachments again, and deleting a file twice is a no-op. Returns false once the time budget is spent.
    def purge_attachments(table, size)
      types = plan.attachment_types(table)
      return true if types.empty?

      owners = (table == Purge::ROOT) ? "$1" : "SELECT id FROM #{quoted(table)} WHERE #{plan.scope(table)}"

      loop do
        return false if out_of_time?

        attachments, blobs = in_batch_transaction do
          attachments = connection.select_rows(<<~SQL, "Organizations::Purge", [organization.id])
            SELECT id, blob_id FROM active_storage_attachments
            WHERE record_type IN (#{quoted_list(types)}) AND record_id IN (#{owners})
            LIMIT #{size}
          SQL
          next [[], []] if attachments.empty?

          attachment_ids, blob_ids = attachments.transpose
          shared = ActiveStorage::Attachment.where(blob_id: blob_ids).where.not(id: attachment_ids).distinct.pluck(:blob_id)
          [attachments, ActiveStorage::Blob.where(id: blob_ids - shared).to_a]
        end
        return true if attachments.empty?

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

        return true if attachments.size < size
      end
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
      Integer(batch_size_override || ((table == Purge::ROOT) ? Purge::Plan::DEFAULT_BATCH_SIZE : plan.batch_size(table)))
    end

    def versions_cursor_key
      "organizations/purge/#{organization.id}/versions_cursor"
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
