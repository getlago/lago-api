# frozen_string_literal: true

FactoryBot.define do
  factory :scim_group_role do
    organization
    scim_group { association :scim_group, organization: }
    role { association :role, organization: }
  end
end
