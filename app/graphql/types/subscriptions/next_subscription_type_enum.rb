# frozen_string_literal: true

module Types
  module Subscriptions
    class NextSubscriptionTypeEnum < Types::BaseEnum
      graphql_name "NextSubscriptionTypeEnum"

      value "upgrade"
      value "downgrade"
    end
  end
end
