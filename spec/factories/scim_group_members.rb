# frozen_string_literal: true

FactoryBot.define do
  factory :scim_group_member do
    organization
    scim_group { association :scim_group, organization: }
    membership { association :membership, organization: }
  end
end
