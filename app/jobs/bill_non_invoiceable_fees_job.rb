# frozen_string_literal: true

class BillNonInvoiceableFeesJob < ApplicationJob
  queue_as do
    if ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_BILLING"])
      :billing
    else
      :default
    end
  end

  retry_on Sequenced::SequenceError, ActiveJob::DeserializationError, wait: :polynomially_longer, attempts: 15, jitter: 0.75

  unique :until_executed, on_conflict: :log, lock_ttl: 24.hours

  def perform(subscriptions, billing_at)
    billing_contexts = subscriptions.map { |subscription| Billing::Context.from(subscription:) }
    result = Invoices::AdvanceChargesService.call(billing_contexts:, billing_at:)
    result.raise_if_error!
  end

  # The hourly billing run enqueues this job again, with a new `billing_at`, until the subscriptions are invoiced.
  # Periodic jobs are locked on the billing date in the customer's timezone, so a backlog doesn't pile up duplicates.
  #
  # Terminated subscriptions (termination, upgrade, downgrade) keep the exact `billing_at`. That job is the last one to
  # bill their fees, so it must not be dropped because a periodic job with an earlier `billing_at` is still queued.
  def lock_key_arguments
    subscriptions, billing_at = arguments
    return arguments if subscriptions.empty? || !subscriptions.all?(&:active?)

    # Subscriptions always belong to the same customer
    [subscriptions, billing_at.in_time_zone(subscriptions.first.customer.applicable_timezone).to_date]
  end
end
