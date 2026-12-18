# frozen_string_literal: true

module Organizations
  # Deletes the rows of organizations from ClickHouse: one `ALTER TABLE ... DELETE` mutation per table of
  # Purge::CLICKHOUSE_TABLES that holds some, then waits for ClickHouse to apply them, for at most `time_budget`.
  # `finished` once no table holds a row of theirs. A later call issues again only the deletes that are no longer
  # running, so a run can stop at any time. `deleted_counts` holds the rows each delete of this call was issued for,
  # and so does the raised error's when the call fails after issuing some.
  class PurgeClickhouseService < BaseService
    Result = BaseResult[:finished, :deleted_counts]

    POLL_INTERVAL = 5.seconds
    CONNECTION_ERRORS = [
      *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES,
      ActiveRecord::ConnectionTimeoutError,
      Net::WriteTimeout,
      Errno::EPIPE,
      Errno::ECONNABORTED,
      Errno::ENETUNREACH,
      IOError
    ].freeze
    # TIMEOUT_EXCEEDED, TOO_SLOW, TOO_MANY_SIMULTANEOUS_QUERIES, SOCKET_TIMEOUT, NETWORK_ERROR, MEMORY_LIMIT_EXCEEDED,
    # TABLE_IS_READ_ONLY, TOO_MANY_PARTS, QUERY_WAS_CANCELLED and KEEPER_EXCEPTION.
    TEMPORARY_ERROR_CODES = [159, 160, 202, 209, 210, 241, 242, 252, 394, 999].freeze
    # UNKNOWN_IDENTIFIER, UNKNOWN_TABLE, SYNTAX_ERROR and ACCESS_DENIED: a 5xx with these codes stays a refusal. Any other
    # code ClickHouse answers with a 5xx is an outage a later run can get past.
    PERMANENT_ERROR_CODES = [47, 60, 62, 497].freeze

    # The message names an error class, a ClickHouse error code or a mutation, never what ClickHouse answered: it can
    # quote the statement or the values of a row.
    class Error < StandardError
      attr_accessor :deleted_counts
    end

    class TemporaryError < Error; end

    def initialize(organization_ids:, time_budget:)
      @organization_ids = organization_ids
      @time_budget = time_budget
      super
    end

    def call
      result.finished = false
      result.deleted_counts = {}
      # Only organizations a deletion request closed, or already deleted.
      live_ids = Organization.where(id: organization_ids, deletion_requested_at: nil).ids
      raise Error, "organizations #{live_ids.join(", ")} are not pending deletion" if live_ids.any?
      return finish if ENV["LAGO_CLICKHOUSE_ENABLED"].blank?

      deadline = monotonic_now + time_budget.to_f

      # Uncached: the executor turns the query cache on for a job, and each poll would read the first count again.
      ::Clickhouse::BaseRecord.uncached do
        # Polls only the tables that still held rows, then counts every table once more before finishing: counting a
        # queue of failed events parses each of them.
        polled = tables
        loop do
          # Mutations first: one that ends between the two reads leaves a stale count, which must not issue it again.
          running = running_mutations
          rows = remaining_rows(polled)
          if rows.empty?
            return finish if polled == tables

            polled = tables
            next
          end
          polled = rows.keys

          rows.except(*running.keys).each { |table, count| delete_rows(table, count) }

          time_left = deadline - monotonic_now
          if time_left <= 0
            # ClickHouse retries a failing mutation; a later run checks it again, until the request fails.
            failing = running.find { |_, mutation| mutation["latest_fail_reason"].present? }
            raise TemporaryError, "mutation #{failing.last["mutation_id"]} on #{failing.first} is failing" if failing

            return result
          end

          sleep([POLL_INTERVAL.to_f, time_left].min)
        end
      end
    rescue Error => e
      raise with_counts(e)
    rescue ActiveRecord::ActiveRecordError, *CONNECTION_ERRORS => e
      raise with_counts(clickhouse_error(e))
    end

    private

    attr_reader :organization_ids, :time_budget

    def finish
      result.finished = true
      result
    end

    def connection
      ::Clickhouse::BaseRecord.connection
    end

    # The tables that store rows here: the dead letter queues are Kafka tables when self-hosted, which store none. Any
    # other engine, such as a Distributed table, would keep the rows out of reach of the deletes.
    def tables
      @tables ||= begin
        engines = connection.select_rows(sanitize(<<~SQL, Purge::CLICKHOUSE_TABLES.keys)).to_h
          SELECT name, engine FROM system.tables WHERE database = currentDatabase() AND name IN (?) ORDER BY name
        SQL
        unsupported = engines.reject { |_, engine| engine.end_with?("MergeTree") || engine == "Kafka" }
        raise Error, "unsupported engine for #{unsupported.map { |table, engine| "#{table} (#{engine})" }.join(", ")}" if unsupported.any?

        engines.select { |_, engine| engine.end_with?("MergeTree") }.keys
      end
    end

    # The tables still holding rows of the organizations, with their count. Rows stay visible until ClickHouse has
    # applied the delete to every part.
    def remaining_rows(tables)
      tables.index_with { |table| connection.select_value(sanitize("SELECT count() FROM #{table} WHERE #{scope(table)}", organization_ids)).to_i }
        .select { |_, count| count.positive? }
    end

    # The deletes of these organizations ClickHouse has not finished applying, by table: a delete naming every one of
    # them, not any mutation that mentions one, such as an update or a delete for other organizations. Recent versions
    # wrap the command in parentheses.
    def running_mutations
      connection.select_all(sanitize(<<~SQL, tables, organization_ids)).to_a.index_by { it["table"] }
        SELECT table, mutation_id, latest_fail_reason FROM system.mutations
        WHERE database = currentDatabase() AND table IN (?) AND NOT is_done
          AND (startsWith(command, 'DELETE WHERE') OR startsWith(command, '(DELETE WHERE'))
          AND arrayAll(id -> position(command, id) > 0, [?])
        ORDER BY create_time
      SQL
    end

    def delete_rows(table, count)
      connection.execute(sanitize("ALTER TABLE #{table} DELETE WHERE #{scope(table)} SETTINGS mutations_sync = 0", organization_ids))
      key = "clickhouse.#{table}"
      result.deleted_counts[key] = result.deleted_counts.fetch(key, 0) + count
    end

    def scope(table)
      "#{Purge::CLICKHOUSE_TABLES.fetch(table)} IN (?)"
    end

    def sanitize(sql, *values)
      ::Clickhouse::BaseRecord.sanitize_sql_array([sql, *values])
    end

    def with_counts(error)
      error.deleted_counts = result.deleted_counts
      error
    end

    def clickhouse_error(error)
      connection_error = [error, error.cause].compact.find { |e| CONNECTION_ERRORS.any? { e.is_a?(it) } }
      code = error.message[/\bCode: (\d+)\./, 1]&.to_i
      # A proxy, or a service restarting, answers a 5xx with no ClickHouse code.
      http_status = error.message[/\AResponse code: (5\d\d)\b/, 1]

      if connection_error
        TemporaryError.new("ClickHouse unreachable: #{connection_error.class}")
      elsif PERMANENT_ERROR_CODES.include?(code)
        Error.new("ClickHouse error #{code}")
      elsif TEMPORARY_ERROR_CODES.include?(code) || (code && http_status)
        TemporaryError.new("ClickHouse error #{code}")
      elsif http_status
        TemporaryError.new("ClickHouse answered #{http_status}")
      else
        Error.new(code ? "ClickHouse error #{code}" : "ClickHouse error #{error.class}")
      end
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
