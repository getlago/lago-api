# frozen_string_literal: true

module Clock
  class SubscriptionsToBeTerminatedJob < ClockJob
    WEBHOOK_TYPE = "subscription.termination_alert"
    private_constant :WEBHOOK_TYPE

    unique :until_executed, on_conflict: :log, lock_ttl: 4.hours

    def perform
      now = Time.current
      today = now.to_date

      Subscription
        .active
        .where.not(ending_at: nil)
        .where(ending_at: sent_at_ranges(now))
        .where(organization_id: WebhookEndpoint.listening_to(WEBHOOK_TYPE).select(:organization_id))
        .in_batches do |subscriptions|
          subscriptions = subscriptions.to_a
          subscription_ids_already_alerted = Webhook.where(
            webhook_type: WEBHOOK_TYPE,
            object_type: "Subscription",
            object_id: subscriptions.map(&:id)
          )
            .where("created_at::date = ?", today)
            .pluck(:object_id)
            .to_set
          subscriptions.filter { |subscription| subscription_ids_already_alerted.exclude?(subscription.id) }
            .each do |subscription|
              SendWebhookJob.perform_later(WEBHOOK_TYPE, subscription)
            end
        end
    end

    private

    # UTC day ranges instead of DATE(ending_at), so the partial index on ending_at serves the query.
    def sent_at_ranges(now)
      sent_at_dates(now).map { |date| date.in_time_zone("UTC")...(date + 1).in_time_zone("UTC") }
    end

    def sent_at_dates(now)
      # NOTE: The alert will be sent 15 and 45 days before the subscription is terminated by default.
      #       You can override the default by setting below env var.
      #       E.g. LAGO_SUBSCRIPTION_TERMINATION_ALERT_SENT_AT_DAYS=1,15,45 will cause it
      #       to be sent at 1, 15, 45 days before subscription terminates, respectively.
      sent_at_days_config = ENV.fetch("LAGO_SUBSCRIPTION_TERMINATION_ALERT_SENT_AT_DAYS", "15,45")
      sent_at_days_config.split(",").map { |day_string| (now + day_string.to_i.days).to_date }
    end
  end
end
