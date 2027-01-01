# frozen_string_literal: true

module Clock
  # NOTE: Subscriptions::TerminateService marks the subscription as terminated and enqueues its terminating
  #       invoice after the commit. If the enqueue fails (e.g. Redis is briefly unavailable), the subscription
  #       stays terminated and the invoice is never generated. This job enqueues the terminating invoice again
  #       for recently terminated subscriptions that do not have one.
  class BillTerminatedSubscriptionsJob < ClockJob
    unique :until_executed, on_conflict: :log, lock_ttl: 4.hours

    # Leave time for the BillSubscriptionJob enqueued by the termination to run
    GRACE_PERIOD = -> { 1.hour.ago }
    LOOKBACK_PERIOD = -> { 7.days.ago }

    def perform
      terminating_invoice_subscriptions = InvoiceSubscription
        .where(invoicing_reason: :subscription_terminating)
        .select(:subscription_id)

      # NOTE: Upgrades and downgrades bill the terminated subscription together with the next one
      next_subscriptions = Subscription
        .where.not(previous_subscription_id: nil)
        .where.not(status: :canceled)
        .select(:previous_subscription_id)

      Subscription
        .terminated
        .on_termination_invoice_generate
        .where(terminated_at: LOOKBACK_PERIOD.call..GRACE_PERIOD.call)
        .where.not(id: terminating_invoice_subscriptions)
        .where.not(id: next_subscriptions)
        .find_each do |subscription|
          BillSubscriptionJob.perform_later(
            [subscription],
            subscription.terminated_at,
            invoicing_reason: :subscription_terminating
          )
        end
    end
  end
end
