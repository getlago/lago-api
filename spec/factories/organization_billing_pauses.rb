# frozen_string_literal: true

FactoryBot.define do
  factory :organization_billing_pause do
    organization
    started_at { 1.month.ago }
    ended_at { Time.current }

    trait :caught_up do
      caught_up_at { Time.current }
    end
  end
end
