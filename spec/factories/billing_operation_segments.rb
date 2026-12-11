# frozen_string_literal: true

FactoryBot.define do
  factory :billing_operation_segment do
    billing_operation
    organization { billing_operation.organization }
    rate_card_rate { association(:rate_card_rate, organization:, rate_card: billing_operation.contract_rate_card.rate_card) }
    position { 0 }
    started_at { billing_operation.coverage_started_at }
    ended_at { billing_operation.coverage_ended_at }
    proration_ratio { 1 }
  end
end
