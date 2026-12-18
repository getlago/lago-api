# frozen_string_literal: true

module OrganizationDeletionRequests
  # Runs one slice of the purge of a due deletion request, for OrganizationDeletionRequests::PurgeJob.
  #
  # A pending request starts once its `purge_at` has passed, unless an invoice of the organization or its sandbox is
  # still generating or a payment is pending: it then stays pending with the reason in `last_error`, and the hourly
  # clock tries again, until HOLD_LIMIT after `purge_at`, when the request fails with that reason. A started request
  # disconnects what Lago keeps outside its database before any row is deleted, once (`disconnected_at`), then deletes
  # both organizations from ClickHouse and waits for it, checking again later, then purges the sandbox, then the
  # production, for at most `time_budget` per call; `resume` tells the job to run again. The ClickHouse step runs for one
  # request at a time and ends once (`clickhouse_purged_at`): when ClickHouse is clean, or CLICKHOUSE_STEP_LIMIT after it
  # started, leaving what is still there to the late sweeps. The transaction that deletes the production row also marks
  # the request purged.
  # A run that finds another one purging the organization leaves the request to it. After each of CLICKHOUSE_SWEEP_DELAYS
  # from the deletion of an organization row, ClickHouse is purged again: a job that ran during the purge can still land
  # rows there.
  #
  # A temporary error leaves the request as it was, with the error and the count of temporary failures in a row in
  # `last_error`, for the hourly clock to try again; the MAX_TEMPORARY_FAILURES-th fails it. Any other error fails the
  # request at once. A failed request raises again and waits for CS to set it back to pending.
  class PurgeService < BaseService
    Result = BaseResult[:deletion_request, :resume, :resume_after]

    TIME_BUDGET = 5.minutes
    HOLD_LIMIT = 7.days
    MAX_TEMPORARY_FAILURES = 5
    # An hour for a job still running, a day for a Kafka consumer stopped for hours.
    CLICKHOUSE_SWEEP_DELAYS = [1.hour, 1.day].freeze
    # The PostgreSQL slice runs at least this long, whatever the disconnects and ClickHouse spent: a run that deletes no
    # row would disconnect again on the next one.
    MIN_POSTGRES_SLICE = 1.minute
    # A run waits this long for ClickHouse to apply its deletes, then the job checks again after CLICKHOUSE_RECHECK_DELAY:
    # a mutation on a large table can take hours, and a job polling all that time would hold a `long_running` thread.
    # The delay stays well below the hour after which the clock restarts a purging request left untouched.
    CLICKHOUSE_WAIT = 30.seconds
    CLICKHOUSE_RECHECK_DELAY = 1.minute
    # Rows can keep landing while a Kafka backlog drains: the PostgreSQL purge then goes ahead, and the late sweeps
    # delete the rest.
    CLICKHOUSE_STEP_LIMIT = 1.hour
    CLICKHOUSE_STEP_LOCK = "organization_deletion_clickhouse_step"
    # Errors a later run can get past: provider outages, timeouts and lock waits. An error with an HTTP status counts
    # only for a 429 or a 5xx.
    TEMPORARY_ERRORS = [
      ::Stripe::APIConnectionError,
      ::Stripe::RateLimitError,
      ::Stripe::APIError,
      LagoHttpClient::HttpError,
      *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES,
      Integrations::Aggregator::DeleteConnectionService::DeletionFailed,
      Organizations::PurgeClickhouseService::TemporaryError,
      ActiveRecord::LockWaitTimeout,
      ActiveRecord::QueryCanceled
    ].freeze
    # Errors whose message is built by Lago from ids, codes and statuses only.
    SAFE_MESSAGE_ERRORS = [
      Integrations::Aggregator::DeleteConnectionService::DeletionFailed,
      Organizations::PurgeClickhouseService::Error
    ].freeze

    def initialize(deletion_request:, time_budget: TIME_BUDGET)
      @deletion_request = deletion_request
      @time_budget = time_budget
      super
    end

    def call
      return result.not_found_failure!(resource: "deletion_request") unless deletion_request

      result.deletion_request = deletion_request
      result.resume = false
      @deadline = monotonic_now + time_budget.to_f
      return result unless start

      production = Organization.find_by(id: deletion_request.organization_id)
      raise ActiveRecord::RecordNotFound, "Organization not found" unless production

      sandbox = production.sandbox_organization
      disconnect([sandbox, production].compact)
      return result unless purge_clickhouse([sandbox, production].compact)

      sandbox ? purge_sandbox(sandbox) : purge_production(production)
      result
    rescue => e # Whatever the error, the request must not stay purging unnoticed.
      raise if record_failure(e)

      result
    end

    private

    attr_reader :deletion_request, :time_budget, :deadline

    # Whether the request is purging once called: a due pending request starts unless something holds it.
    def start
      deletion_request.with_lock do
        next deletion_request.purging? unless deletion_request.pending?
        next false if deletion_request.purge_at.future?

        if (reason = deletion_request.hold_reason)
          if Time.current >= deletion_request.purge_at + HOLD_LIMIT
            mark_failed("reason" => reason)
          else
            hold(reason)
          end
          next false
        end

        deletion_request.update!(status: :purging, started_at: Time.current, attempts: deletion_request.attempts + 1, last_error: nil)
        trace(:purging, attempts: deletion_request.attempts)
        true
      end
    end

    # Alerts once per reason, as the clock checks again every hour.
    def hold(reason)
      last_error = {"reason" => reason}
      return if deletion_request.last_error == last_error

      deletion_request.update!(last_error:)
      trace(:held, reason:)
    end

    # Before any row is deleted: the credentials to reach the outside go with the rows. Once, even when a later step
    # fails before deleting anything.
    def disconnect(organizations)
      return if deletion_request.disconnected_at

      DisconnectService.call!(organizations:)
      deletion_request.update!(disconnected_at: Time.current)
    end

    # Before any organization row goes, the ClickHouse deletes of both are applied. Checked again on each run, which
    # issues again only a delete ClickHouse no longer runs, until the step ends. Rows that land later, sandbox ones
    # included, are deleted by the sweeps each organization's deletion enqueues: `purged` does not mean ClickHouse holds
    # none.
    def purge_clickhouse(organizations)
      return true if deletion_request.clickhouse_purged_at

      # A session lock, as the step waits on ClickHouse outside any transaction: two runs that overlap, of this request
      # or of another, never issue the deletes twice nor both take the turn.
      lock = OrganizationDeletionRequest.with_advisory_lock_result(CLICKHOUSE_STEP_LOCK, timeout_seconds: 0) do
        clickhouse_turn? ? run_clickhouse_step(organizations) : wait_for_clickhouse
      end
      lock.lock_was_acquired? ? lock.result : wait_for_clickhouse
    end

    def run_clickhouse_step(organizations)
      deletion_request.update!(clickhouse_started_at: Time.current) unless deletion_request.clickhouse_started_at
      purge = Organizations::PurgeClickhouseService.call!(
        organization_ids: organizations.map(&:id), time_budget: [time_left, CLICKHOUSE_WAIT.to_f].min
      )
      save_progress(purge.deleted_counts) if purge.deleted_counts.any? || !purge.finished
      return wait_for_clickhouse unless purge.finished || clickhouse_step_expired?

      unless purge.finished
        Rails.logger.info("Organization deletion request #{deletion_request.id}: ClickHouse step past its limit, left to the late sweeps")
      end
      deletion_request.update!(clickhouse_purged_at: Time.current)
      true
    rescue Organizations::PurgeClickhouseService::Error => e
      # The deletes issued before the error are running: a later run skips them, so their rows are counted now. Not
      # through save_progress, which would clear the count of temporary failures.
      MergeProgressService.call!(deletion_request:, deleted_counts: e.deleted_counts) if e.deleted_counts.present?
      raise
    end

    # Each ClickHouse step issues mutations that rewrite the parts of the largest tables: one request at a time, the one
    # whose step started first, then the oldest started.
    def clickhouse_turn?
      first = OrganizationDeletionRequest.purging.where(clickhouse_purged_at: nil)
        .order(Arel.sql("clickhouse_started_at ASC NULLS LAST"), :started_at, :id).first
      first.nil? || first.id == deletion_request.id
    end

    def clickhouse_step_expired?
      Time.current >= deletion_request.clickhouse_started_at + CLICKHOUSE_STEP_LIMIT
    end

    # Touches the request, as the clock restarts a purging request left untouched.
    def wait_for_clickhouse
      deletion_request.update!(updated_at: Time.current)
      result.resume = true
      result.resume_after = CLICKHOUSE_RECHECK_DELAY
      false
    end

    def purge_sandbox(sandbox)
      return unless (purge = purge_organization(sandbox, on_purged: ->(_) { sweep_clickhouse_later(sandbox.id) }))

      save_progress(purge.deleted_counts, versions_cursors: {sandbox.id => purge.versions_cursor})
      result.resume = true
    end

    def purge_production(production)
      return unless (purge = purge_organization(production, on_purged: method(:mark_purged)))

      if purge.finished
        trace(:purged, deleted_rows: deletion_request.deleted_counts.values.sum)
      else
        save_progress(purge.deleted_counts, versions_cursors: {production.id => purge.versions_cursor})
        result.resume = true
      end
    end

    # Nil when another run holds the purge of the organization, such as one the clock restarted while the first was
    # still running: that run saves its progress and asks for the next one, so this one leaves the request as it is.
    def purge_organization(organization, **)
      versions_cursor = deletion_request.versions_cursors[organization.id].to_i
      Organizations::PurgeService.call!(organization:, time_budget: [time_left, MIN_POSTGRES_SLICE.to_f].max, versions_cursor:, **)
    rescue BaseService::ConflictFailure => e
      raise unless e.code == "purge_in_progress"

      Rails.logger.info("Organization deletion request #{deletion_request.id}: purge of #{organization.id} already running")
      nil
    end

    # In the transaction that deletes the organization row.
    def mark_purged(deleted_counts)
      MergeProgressService.call!(deletion_request:, deleted_counts:, attributes: {status: :purged, purged_at: Time.current, last_error: nil})
      sweep_clickhouse_later(deletion_request.organization_id)
    end

    # In the transaction that deletes the organization row. A job that ran during the purge, such as a retry, can land
    # rows of the organization in ClickHouse after its deletes, through Kafka. One sweep enqueues the next once it is
    # done, so a sweep enqueued again by hand never runs next to them.
    def sweep_clickhouse_later(organization_id)
      first, *later = CLICKHOUSE_SWEEP_DELAYS
      next_sweep_waits = [first, *later].each_cons(2).map { |previous, delay| (delay - previous).to_i }
      after_commit do
        Organizations::PurgeClickhouseJob.set(wait: first).perform_later([organization_id], deletion_request.id, next_sweep_waits)
      end
    end

    # Touches the request even when nothing was deleted: the clock restarts a purging request left untouched. A finished
    # slice also resets the count of temporary failures.
    def save_progress(deleted_counts, versions_cursors: {})
      MergeProgressService.call!(deletion_request:, deleted_counts:, versions_cursors:, attributes: {last_error: nil, updated_at: Time.current})
      Rails.logger.info("Organization deletion request #{deletion_request.id}: purge slice #{deleted_counts.to_json}")
    end

    # Returns whether the request failed. A temporary error leaves it pending, or purging and touched, so the clock
    # starts it again within the hour.
    def record_failure(error)
      return true unless deletion_request

      # Reloaded: a failed write, such as the purged mark rolled back with its delete, leaves the record dirty.
      deletion_request.reload
      return true if deletion_request.purged?

      last_error = error_details(error)
      if temporary?(error)
        last_error["temporary_failures"] = deletion_request.last_error.to_h["temporary_failures"].to_i + 1

        if last_error["temporary_failures"] < MAX_TEMPORARY_FAILURES
          deletion_request.update!(last_error:, updated_at: Time.current)
          Rails.logger.warn("Organization deletion request #{deletion_request.id}: temporary failure #{last_error.to_json}")
          return false
        end
      end

      mark_failed(last_error)
      true
    end

    def mark_failed(last_error)
      deletion_request.update!(status: :failed, failed_at: Time.current, last_error:)
      trace(:failed, **last_error.symbolize_keys)
    end

    def temporary?(error)
      return false if TEMPORARY_ERRORS.none? { error.is_a?(it) }

      status = (error.is_a?(LagoHttpClient::HttpError) ? error.error_code : error.try(:http_status)).to_i
      status.zero? || status == 429 || status >= 500
    end

    # Never a database or provider message: it can quote the values of a row or of a statement.
    def error_details(error)
      details = {"class" => error.class.name}
      pg_result = error.cause.try(:result) if error.is_a?(ActiveRecord::StatementInvalid)

      if pg_result
        details["sqlstate"] = pg_result.error_field(PG::Result::PG_DIAG_SQLSTATE)
        details["table"] = pg_result.error_field(PG::Result::PG_DIAG_TABLE_NAME)
        details["constraint"] = pg_result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME)
      elsif error.is_a?(BaseService::FailedResult)
        details["message"] = error.result.error.try(:code) || error.result.error.try(:error_code)
      elsif SAFE_MESSAGE_ERRORS.any? { error.is_a?(it) }
        details["message"] = error.message
      end

      details.compact
    end

    # What is left of `time_budget` once ClickHouse has been waited for.
    def time_left
      [deadline - monotonic_now, 0].max
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # One log line per transition, and a Slack alert for the ones CS follows.
    def trace(event, **details)
      Rails.logger.info("Organization deletion request #{deletion_request.id}: #{event} #{details.to_json}")
      NotifyJob.perform_after_commit(deletion_request.id, event.to_s)
    end
  end
end
