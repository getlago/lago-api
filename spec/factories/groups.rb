# frozen_string_literal: true

FactoryBot.define do
  factory :group do
    billable_metric
    key { "region" }
    value { Faker::Address.country_code }
  end

  factory :group_property do
    charge factory: :standard_charge
    group { association(:group, billable_metric: charge.billable_metric) }
    values { {"amount" => "10"} }
  end
end
