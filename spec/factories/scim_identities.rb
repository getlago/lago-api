# frozen_string_literal: true

FactoryBot.define do
  factory :scim_identity do
    organization
    resource_type { "user" }
    resource_id { SecureRandom.uuid }
    external_id { SecureRandom.uuid }
    scim_user_name { Faker::Internet.email }
    raw_payload { {} }
  end
end
