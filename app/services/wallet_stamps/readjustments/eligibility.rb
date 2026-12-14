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
        verdicts = overflow.keys.map { |subscription_id, period_start, metric_id, _| [subscription_id, period_start, metric_id] }.uniq.map { plannable?(*it) }

        result.plannable = verdicts.any?
        result.skips = skips
        result
      end

      private

      attr_reader :customer, :overflow, :subscriptions

      def skips
        @skips ||= []
      end

      def plannable?(subscription_id, period_start, billable_metric_id)
        guard = Guard.call!(customer:, subscription_id:, period_start:, billable_metric_id:, several_active: subscriptions.size > 1)
        return true unless guard.skip

        skips << Skip.log(customer, guard.skip[:reason], **guard.skip.except(:reason))
        false
      end
    end
  end
end
