# frozen_string_literal: true

module Subscriptions
  module ActivationRules
    module Payment
      class SatisfyForZeroAmountService < BaseService
        Result = BaseResult[:subscription]

        def initialize(subscription:)
          @subscription = subscription
          super
        end

        def call
          EvaluateService.call!(rule: subscription.activation_rules.payment.sole, status: :satisfied)
          ActivationRules::ResolveSubscriptionStatusService.call!(subscription:)

          result.subscription = subscription
          result
        end

        private

        attr_reader :subscription
      end
    end
  end
end
