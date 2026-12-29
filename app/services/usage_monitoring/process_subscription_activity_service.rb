# frozen_string_literal: true

module UsageMonitoring
  class ProcessSubscriptionActivityService < BaseService
    Result = BaseResult

    def initialize(subscription_activity:)
      @subscription_activity = subscription_activity
      @subscription = subscription_activity.subscription
      super
    end

    def call
      return release_activity if subscription_activity.organization.billing_paused?

      unless subscription.active?
        subscription_activity.delete
        return result
      end

      exception_to_raise = nil
      lifetime_usage = find_or_create_lifetime_usage

      # NOTE: We would typically have one jobs for progressive billing and one job for Alerting
      #       but in order to reduce calls to `current_usage`, we do both in the same job.
      #       A simple rescue is added so ensure we process alert even if progressive billing breaks
      #       The subscription_activity is deleted if something raise.
      #       We believe it's a good tradeoff because they should rarely raise but this can change in the future

      begin
        # Note we rely on the jobs rather than on the services to take advantage of the job's uniqueness strategy
        if organization.using_lifetime_usage?
          LifetimeUsages::RecalculateAndCheckJob.perform_now(lifetime_usage, current_usage:)
        end
      rescue => e
        exception_to_raise = e
      end

      alerts = Alert.where(
        subscription_external_id: subscription.external_id,
        organization_id: subscription_activity.organization_id
      ).load

      begin
        EvaluateSubscriptionUsageAlertsService.call(
          subscription:,
          alerts:,
          lifetime_usage:,
          # NOTE: reuse the usage built for progressive billing, so it is not computed twice
          full_plan_usage: @full_plan_usage
        )
      rescue => e
        exception_to_raise ||= e
      end

      subscription_activity.delete

      if exception_to_raise
        raise exception_to_raise
      end

      result
    end

    private

    delegate :organization, to: :subscription

    attr_reader :subscription_activity, :subscription

    # Enqueued before the deactivation: handed back to the sweep, which picks it up after the reactivation.
    def release_activity
      subscription_activity.update_columns(enqueued: false, enqueued_at: nil) # rubocop:disable Rails/SkipsModelValidations
      result
    end

    def current_usage
      full_plan_usage&.usage
    end

    def full_plan_usage
      @full_plan_usage ||= begin
        snapshot = UsageSnapshot.measure do
          ::Invoices::CustomerUsageService.call(
            customer: subscription.customer,
            subscription:,
            apply_taxes: false, # Never use taxes for alerting
            with_cache: true,
            use_usage_buckets: true
          ).usage
        end
        snapshot if snapshot.usage
      end
    end

    def find_or_create_lifetime_usage
      subscription.lifetime_usage || subscription.create_lifetime_usage!(organization:)
    end
  end
end
