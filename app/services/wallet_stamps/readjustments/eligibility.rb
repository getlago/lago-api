# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # Whether a run could plan anything for an overflow, before one is armed: it asks the plan's own Guard
    # of every (subscription, period, metric) of the overflow, so arming for a customer the plan skips
    # would not cost a refresh and a walk to read nothing. Logs each skip once per call.
    class Eligibility < BaseService
      Result = BaseResult[:plannable, :skips]

      # overflow: as the detection reports it, per (subscription id, period start, metric id, code).
      # subscriptions: the customer's active ones.
      def initialize(customer:, overflow:, subscriptions:)
        @customer = customer
        @overflow = overflow
        @subscriptions = subscriptions

        super
      end

      def call
        result.skips = []

        if subscriptions.size > 1
          result.skips << Skip.log(customer, :several_subscriptions, subscription_ids: subscriptions.map(&:id).join(","))
          result.plannable = false
        else
          period_cache = {}
          unproven = Marker.unproven(customer)
          verdicts = overflow.keys.map { |subscription_id, period_start, metric_id, _| [subscription_id, period_start, metric_id] }.uniq.map { plannable?(*it, period_cache, unproven) }
          result.plannable = verdicts.any?
        end

        result
      end

      private

      attr_reader :customer, :overflow, :subscriptions

      def plannable?(subscription_id, period_start, billable_metric_id, period_cache, unproven)
        guard = Guard.call!(
          customer:,
          subscription_id:,
          period_start:,
          billable_metric_id:,
          several_active: false,
          subscription: subscriptions.find { it.id == subscription_id },
          period_cache:,
          unproven:
        )
        return true unless guard.skip

        result.skips << Skip.log(customer, guard.skip[:reason], **guard.skip.except(:reason))
        false
      end
    end
  end
end
