# frozen_string_literal: true

FactoryBot.define do
  factory :organization_deletion_request do
    organization_id { create(:organization, deletion_requested_at: Time.current).id }
    association :requested_by_user, factory: :user
    status { :pending }
    purge_at { Time.current }
    reason { "The customer asked for the deletion of their data" }
  end
end
