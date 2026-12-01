# frozen_string_literal: true

FactoryBot.define do
  factory :rate_limiting do
    organization
    tag { "self_serve_production" }
  end
end
