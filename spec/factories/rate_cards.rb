# frozen_string_literal: true

FactoryBot.define do
  factory :rate_card do
    organization
    product { association(:product, organization:) }
    name { Faker::Commerce.product_name }
    code { Faker::Alphanumeric.alphanumeric(number: 10) }
    description { "test description" }
    currency { "EUR" }
    billing_timing { "arrears" }
    proration { false }
    display_on_invoice { true }

    trait :advance do
      billing_timing { "advance" }
    end

    trait :with_filter do
      product_filter { association(:product_filter, organization:, product:) }
    end

    # A card only prices once it has a rate (Billing::RateCards::Schedule).
    trait :with_rate do
      transient do
        rate_effective_from { Time.utc(2026, 1, 1) }
      end

      after(:create) do |rate_card, evaluator|
        create(:rate_card_rate, organization: rate_card.organization, rate_card:, effective_from: evaluator.rate_effective_from)
      end
    end
  end
end
