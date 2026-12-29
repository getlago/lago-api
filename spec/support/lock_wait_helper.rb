# frozen_string_literal: true

module LockWaitHelper
  # Sessions of the test database waiting on a row or table lock, for race specs that wait until a thread is blocked
  def lock_waits
    ApplicationRecord.connection.select_value(
      "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock'"
    )
  end

  # Start the competing write before this transaction commits. Read its result after commit.
  def start_before_commit(&write)
    thread = Thread.new { ApplicationRecord.connection_pool.with_connection(&write) }
    Timeout.timeout(10) do
      until thread.join(0.01)
        # PostgreSQL caches pg_stat_activity for the duration of a transaction.
        ApplicationRecord.connection.execute("SELECT pg_stat_clear_snapshot()")
        break if lock_waits.positive?
      end
    end
    thread
  end
end
