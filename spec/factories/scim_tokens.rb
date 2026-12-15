# frozen_string_literal: true

FactoryBot.define do
  factory :scim_token do
    organization
    sequence(:name) { |n| "SCIM token #{n}" }

    trait :expired do
      expires_at { 1.day.ago }
    end
  end
end
