# frozen_string_literal: true

FactoryBot.define do
  factory :integration_resource do
    association :syncable, factory: %i[invoice payment credit_note].sample
    association :integration, factory: :netsuite_integration
    organization { integration&.organization || association(:organization) }
    external_id { SecureRandom.uuid }

    trait :fonoa_tax_calculation do
      resource_type { "tax_calculation" }
      syncable { association(:invoice, organization:) }
      association :integration, factory: :fonoa_integration
    end
  end
end
