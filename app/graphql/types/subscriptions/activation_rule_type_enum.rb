# frozen_string_literal: true

module Types
  module Subscriptions
    class ActivationRuleTypeEnum < Types::BaseEnum
      graphql_name "ActivationRuleTypeEnum"

      Subscription::ActivationRule::TYPES.each_key do |type|
        value type
      end
    end
  end
end
