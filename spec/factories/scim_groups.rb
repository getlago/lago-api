# frozen_string_literal: true

FactoryBot.define do
  factory :scim_group do
    organization
    sequence(:display_name) { |n| "SCIM group #{n}" }
  end
end
