# frozen_string_literal: true

module UsageMonitoring
  class ProcessSubscriptionActivityJob < ApplicationJob
    queue_as do
      Utils::DedicatedWorkerConfig.queue_for(
        SubscriptionActivity.where(id: arguments.first).pick(:organization_id),
        dedicated: Utils::DedicatedWorkerConfig::DEDICATED_ALERTS_QUEUE,
        default: ActiveModel::Type::Boolean.new.cast(ENV["SIDEKIQ_ALERTS"]) ? :alerts : :default
      )
    end

    def perform(subscription_activity_id, attempt = 1)
      subscription_activity = SubscriptionActivity.find_by(id: subscription_activity_id)
      return unless subscription_activity

      ProcessSubscriptionActivityService.call!(subscription_activity:)
    rescue => e
      Sentry.capture_exception(e) if defined?(Sentry)
      if attempt > 3
        SubscriptionActivity.where(id: subscription_activity_id).delete_all
        raise e
      end
      self.class.perform_after_commit(subscription_activity_id, attempt + 1)
    end
  end
end
