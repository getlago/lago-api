# frozen_string_literal: true

FactoryBot.define do
  factory :contract do
    customer
    organization { customer&.organization || association(:organization) }
    catalog_plan { nil }
    # As the services store it. A row written before the column existed is created with sync_from_plan: nil.
    sync_from_plan { catalog_plan && true }
    # As the services store it. A row written before the column existed is created with currency: nil.
    currency { catalog_plan&.currency || customer&.currency || organization&.default_currency }
    status { :active }
    external_id { SecureRandom.uuid }
    sequence(:code) { |n| "contract-#{n}" }
    started_at { 1.day.ago }

    trait :draft do
      status { :draft }
    end

    trait :pending do
      status { :pending }
      started_at { 1.day.from_now }
    end

    trait :terminated do
      status { :terminated }
      terminated_at { Time.current }
    end

    trait :canceled do
      status { :canceled }
      canceled_at { Time.current }
    end
  end
end
