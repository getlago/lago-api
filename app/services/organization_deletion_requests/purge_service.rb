# frozen_string_literal: true

module OrganizationDeletionRequests
  # Runs one slice of the purge of a due deletion request, for OrganizationDeletionRequests::PurgeJob.
  #
  # A pending request starts once its `purge_at` has passed, unless an invoice of the organization or its sandbox is
  # still generating or a payment is pending: it then stays pending with the reason in `last_error`, and the hourly
  # clock tries again. A started request disconnects what Lago keeps outside its database before any row is deleted,
  # then purges the sandbox, then the production, for at most `time_budget` per call; `resume` tells the job to run
  # again. The transaction that deletes the production row also marks the request purged. A run that finds another one
  # purging the organization leaves the request to it.
  #
  # Any other error marks the request failed and raises again: it waits for CS to set it back to pending.
  class PurgeService < BaseService
    Result = BaseResult[:deletion_request, :resume]

    TIME_BUDGET = 5.minutes
    PENDING_PAYMENT_STATUSES = %w[pending processing].freeze
    # Errors whose message is built by Lago from ids, codes and statuses only.
    SAFE_MESSAGE_ERRORS = [Integrations::Aggregator::DeleteConnectionService::DeletionFailed].freeze

    def initialize(deletion_request:, time_budget: TIME_BUDGET)
      @deletion_request = deletion_request
      @time_budget = time_budget
      super
    end

    def call
      return result.not_found_failure!(resource: "deletion_request") unless deletion_request

      result.deletion_request = deletion_request
      result.resume = false
      return result unless start

      production = Organization.find_by(id: deletion_request.organization_id)
      raise ActiveRecord::RecordNotFound, "Organization not found" unless production

      sandbox = production.sandbox_organization
      # Before any row is deleted: the credentials to reach the outside go with the rows.
      DisconnectService.call!(organizations: [sandbox, production].compact) if deletion_request.deleted_counts.empty?

      sandbox ? purge_sandbox(sandbox) : purge_production(production)
      result
    rescue => e # Whatever the error, the request must not stay purging: CS sees it failed and retries it.
      record_failure(e)
      raise
    end

    private

    attr_reader :deletion_request, :time_budget

    # Whether the request is purging once called: a due pending request starts unless something holds it.
    def start
      deletion_request.with_lock do
        next deletion_request.purging? unless deletion_request.pending?
        next false if deletion_request.purge_at.future?

        if (reason = hold_reason)
          hold(reason)
          next false
        end

        deletion_request.update!(status: :purging, started_at: Time.current, attempts: deletion_request.attempts + 1, last_error: nil)
        trace(:purging, attempts: deletion_request.attempts)
        true
      end
    end

    # The final invoices and payments of the terminations must settle first: the purge would delete them midway.
    def hold_reason
      organization_ids = [deletion_request.organization_id, *Organization.where(production_organization_id: deletion_request.organization_id).ids]

      if Invoice.where(organization_id: organization_ids, status: :generating).exists?
        "invoice_generating"
      elsif Payment.where(organization_id: organization_ids, payable_payment_status: PENDING_PAYMENT_STATUSES).exists?
        "payment_pending"
      end
    end

    # Alerts once per reason, as the clock checks again every hour.
    def hold(reason)
      last_error = {"reason" => reason}
      return if deletion_request.last_error == last_error

      deletion_request.update!(last_error:)
      trace(:held, reason:)
    end

    def purge_sandbox(sandbox)
      return unless (purge = purge_organization(sandbox))

      save_progress(purge.deleted_counts)
      result.resume = true
    end

    def purge_production(production)
      return unless (purge = purge_organization(production, on_purged: method(:mark_purged)))

      if purge.finished
        trace(:purged, deleted_rows: deletion_request.deleted_counts.values.sum)
      else
        save_progress(purge.deleted_counts)
        result.resume = true
      end
    end

    # Nil when another run holds the purge of the organization, such as one the clock restarted while the first was
    # still running: that run saves its progress and asks for the next one, so this one leaves the request as it is.
    def purge_organization(organization, **)
      Organizations::PurgeService.call!(organization:, time_budget:, **)
    rescue BaseService::ConflictFailure => e
      raise unless e.code == "purge_in_progress"

      Rails.logger.info("Organization deletion request #{deletion_request.id}: purge of #{organization.id} already running")
      nil
    end

    # In the transaction that deletes the organization row.
    def mark_purged(deleted_counts)
      deletion_request.update!(status: :purged, purged_at: Time.current, deleted_counts: merged_counts(deleted_counts))
    end

    # Touches the request even when nothing was deleted: the clock restarts a purging request left untouched.
    def save_progress(deleted_counts)
      deletion_request.update!(deleted_counts: merged_counts(deleted_counts), updated_at: Time.current)
      Rails.logger.info("Organization deletion request #{deletion_request.id}: purge slice #{deleted_counts.to_json}")
    end

    def merged_counts(deleted_counts)
      deletion_request.deleted_counts.merge(deleted_counts) { |_, previous, deleted| previous + deleted }
    end

    def record_failure(error)
      return unless deletion_request

      # Reloaded: a failed write, such as the purged mark rolled back with its delete, leaves the record dirty.
      deletion_request.reload
      return if deletion_request.purged?

      deletion_request.update!(status: :failed, failed_at: Time.current, last_error: error_details(error))
      trace(:failed, **deletion_request.last_error.symbolize_keys)
    end

    # Never a database or provider message as such: it can quote the values of a row.
    def error_details(error)
      details = {"class" => error.class.name}
      pg_result = error.cause.try(:result) if error.is_a?(ActiveRecord::StatementInvalid)

      if pg_result
        details["message"] = pg_result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY)
        details["table"] = pg_result.error_field(PG::Result::PG_DIAG_TABLE_NAME)
        details["constraint"] = pg_result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME)
      elsif error.is_a?(BaseService::FailedResult)
        details["message"] = error.result.error.try(:code) || error.result.error.try(:error_code)
      elsif SAFE_MESSAGE_ERRORS.any? { error.is_a?(it) }
        details["message"] = error.message
      end

      details.compact
    end

    # One log line per transition, and a Slack alert for the ones CS follows.
    def trace(event, **details)
      Rails.logger.info("Organization deletion request #{deletion_request.id}: #{event} #{details.to_json}")
      NotifyJob.perform_after_commit(deletion_request.id, event.to_s)
    end
  end
end
