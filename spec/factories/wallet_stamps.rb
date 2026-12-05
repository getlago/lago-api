# frozen_string_literal: true

FactoryBot.define do
  factory :wallet_stamp do
    customer
    organization { customer&.organization || association(:organization) }
    wallet_code { "wallet_a" }
    effective_from { Time.current.change(usec: 0) }
  end
end
