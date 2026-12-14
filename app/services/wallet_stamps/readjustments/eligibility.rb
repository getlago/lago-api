# frozen_string_literal: true

module WalletStamps
  module Readjustments
    # Whether a run could plan anything for an overflow, before one is armed: the plan skips a customer
    # with several active subscriptions and a metric or charge it cannot price, so arming for those would
    # cost a refresh and a walk to read nothing. Logs each skip once per call.
    class Eligibility < BaseService
      Result = BaseResult[:plannable, :skips]

      # overflow: as the detection reports it, per (subscription id, period start, metric id, code).
      def initialize(customer:, overflow:, subscriptions:)
        @customer = customer
        @overflow = overflow
        @subscriptions = subscriptions

        super
      end

      def call
        result.skips = []
        result.plannable = false

        if subscriptions.size > 1
          result.skips << Skip.log(customer, :several_subscriptions, subscription_ids: subscriptions.map(&:id).join(","))
        else
          verdicts = overflow.keys.map { |subscription_id, _, metric_id, _| [subscription_id, metric_id] }.uniq.map { plannable?(*it) }
          result.plannable = verdicts.any?
        end

        result
      end

      private

      attr_reader :customer, :overflow, :subscriptions

      def plannable?(subscription_id, metric_id)
        subscription = subscriptions.find { it.id == subscription_id } || customer.subscriptions.find_by(id: subscription_id)
        billable_metric = customer.organization.billable_metrics.find_by(id: metric_id)
        return false unless subscription && billable_metric

        skip = ChargeCheck.call!(subscription:, billable_metric:).skip
        result.skips << Skip.log(customer, skip[:reason], subscription_id:, **skip.except(:reason)) if skip
        skip.nil?
      end
    end
  end
end
