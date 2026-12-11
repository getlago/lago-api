# frozen_string_literal: true

FactoryBot.define do
  factory :quantified_event do
    organization
    billable_metric { association(:billable_metric, organization:) }
    external_subscription_id { "sub_#{SecureRandom.hex}" }
    added_at { Time.current }
  end
end
