# frozen_string_literal: true

FactoryBot.define do
  [
    :netsuite,
    :xero,
    :quickbooks,
    :anrok,
    :avalara
  ].each do |integration_type|
    factory "#{integration_type}_mapping", class: "IntegrationMappings::#{integration_type.to_s.camelize}Mapping" do
      association :integration, factory: "#{integration_type}_integration"
      association :mappable, factory: :add_on
      organization { integration&.organization || association(:organization) }
      billing_entity { nil }

      settings do
        {
          external_id: "#{integration_type}-123",
          external_account_code: "#{integration_type}-code-1",
          external_name: "Credits and Discounts"
        }
      end
    end
  end

  factory :fonoa_mapping, class: "IntegrationMappings::FonoaMapping" do
    association :integration, factory: :fonoa_integration
    association :mappable, factory: :billable_metric
    organization { integration&.organization || association(:organization) }
    billing_entity { nil }

    settings do
      {
        external_id: "fs_0504020000",
        external_name: "Software as a service"
      }
    end

    before(:create) do |mapping|
      unless IntegrationItem.tax.exists?(integration_id: mapping.integration_id, external_id: mapping.external_id)
        create(:integration_item, integration: mapping.integration, organization: mapping.organization,
          item_type: :tax, external_id: mapping.external_id)
      end
    end
  end

  factory :stripe_mapping, class: "IntegrationMappings::StripeMapping" do
    association :integration, factory: :stripe_invoicing_integration
    association :mappable, factory: :product
    organization { integration&.organization || association(:organization) }
    billing_entity { nil }

    settings do
      {
        external_id: "prod_123",
        external_name: "Telephony"
      }
    end
  end
end
