# frozen_string_literal: true

class ApplicationJob < ActiveJob::Base
  sidekiq_options retry: 0

  MAX_LOCK_RETRY_ATTEMPTS = 25
  MAX_LOCK_RETRY_DELAY = 16 # seconds

  # This is a generic error to trigger the retry of any job
  # The max attempt is set to avoid infinite loops
  retry_on RetriableError, wait: :polynomially_longer, attempts: 20

  # This method is used to perform a job after a commit.
  #
  # It is meant to avoid race-conditions where a job run before changes are committed to the DB and we end up with stale
  # data in the job.
  #
  # It is also possible to rely on `ActiveJob::Base.enqueue_after_transaction_commit` but this doesn't allow incremental
  # changes, and it takes the activejob-uniqueness lock before the commit, so a rollback leaves the lock in place.
  #
  # Configured jobs get the same method from `config/initializers/enqueue_after_commit.rb`, e.g.
  # `Invoices::UpdateFeesPaymentStatusJob.set(wait: 30.seconds).perform_after_commit(invoice)`.
  #
  def self.perform_after_commit(...)
    AfterCommitEverywhere.after_commit do
      perform_later(...)
    end
  end

  # This method wraps ActiveJob.perform_all_later with a runtime check to ensure
  # that none of the jobs have uniqueness enabled, as perform_all_later bypasses
  # the before_enqueue callbacks used by activejob-uniqueness.
  #
  def self.perform_all_later(jobs)
    ensure_no_unique_jobs!(jobs)

    ActiveJob.perform_all_later(jobs) # rubocop:disable Lago/ActiveJobPerformAllLater
  end

  # Same as `perform_all_later`, enqueued once the transaction commits, as `perform_after_commit` does.
  # The unique job check runs at once, so the error is raised in the caller.
  #
  def self.perform_all_after_commit(jobs)
    ensure_no_unique_jobs!(jobs)

    AfterCommitEverywhere.after_commit do
      perform_all_later(jobs)
    end
  end

  def self.ensure_no_unique_jobs!(jobs)
    unique_jobs = jobs.select { |job| job.class.lock_strategy_class }
    if unique_jobs.any?
      raise ArgumentError, "perform_all_later is not compatible with unique jobs: #{unique_jobs.map { |j| j.class.name }.uniq.join(", ")}"
    end
  end
  private_class_method :ensure_no_unique_jobs!

  # This method is a generic proc for specifying random wait between retries
  # Usage:
  # retry_on ExceptionClass, attempts: 5, wait: random_delay(16)
  #
  def self.random_delay(max_seconds)
    ->(*) { rand(0...max_seconds) }
  end

  # This method is a generic proc for using with lock retry attempts
  # Usage:
  # retry_on ExceptionClass, attempts: 5, wait: random_lock_retry_delay
  #
  def self.random_lock_retry_delay
    random_delay(MAX_LOCK_RETRY_DELAY)
  end

  # This method is a generic proc for specifying a linearly growing wait between retries.
  # The delay grows by `step_seconds` per attempt, is capped at `max_seconds` and carries its
  # own jitter so that retries of jobs that failed on the same event do not realign on the
  # same window.
  #
  # Usage:
  # retry_on ExceptionClass, attempts: 10, wait: linear_delay(5, max_seconds: 30)
  #
  def self.linear_delay(step_seconds, max_seconds: nil)
    lambda do |executions|
      delay = step_seconds * executions
      delay = [delay, max_seconds].min if max_seconds

      delay + rand(0...step_seconds)
    end
  end
end
