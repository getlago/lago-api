# frozen_string_literal: true

FactoryBot.define do
  factory :netsuite_customer, class: "IntegrationCustomers::NetsuiteCustomer" do
    association :integration, factory: :netsuite_integration
    customer
    organization { customer&.organization || integration&.organization || association(:organization) }
    type { "IntegrationCustomers::NetsuiteCustomer" }
    external_customer_id { SecureRandom.uuid }
    is_default { true }

    settings do
      {sync_with_provider: true, subsidiary_id: Faker::Number.number(digits: 3)}
    end
  end

  factory :anrok_customer, class: "IntegrationCustomers::AnrokCustomer" do
    association :integration, factory: :anrok_integration
    customer
    organization { customer&.organization || integration&.organization || association(:organization) }
    type { "IntegrationCustomers::AnrokCustomer" }
    external_customer_id { SecureRandom.uuid }
    category { "tax" }
    is_default { true }

    settings do
      {sync_with_provider: true}
    end
  end

  factory :avalara_customer, class: "IntegrationCustomers::AvalaraCustomer" do
    association :integration, factory: :avalara_integration
    customer
    organization { customer&.organization || integration&.organization || association(:organization) }
    type { "IntegrationCustomers::AvalaraCustomer" }
    external_customer_id { SecureRandom.uuid }
    category { "tax" }
    is_default { true }

    settings do
      {sync_with_provider: true}
    end
  end

  factory :fonoa_customer, class: "IntegrationCustomers::FonoaCustomer" do
    association :integration, factory: :fonoa_integration
    customer
    organization { customer&.organization || integration&.organization || association(:organization) }
    type { "IntegrationCustomers::FonoaCustomer" }
  end

  factory :xero_customer, class: "IntegrationCustomers::XeroCustomer" do
    association :integration, factory: :xero_integration
    customer
    organization { customer&.organization || integration&.organization || association(:organization) }
    type { "IntegrationCustomers::XeroCustomer" }
    external_customer_id { SecureRandom.uuid }
    is_default { true }

    settings do
      {sync_with_provider: true}
    end
  end

  factory :quickbooks_customer, class: "IntegrationCustomers::QuickbooksCustomer" do
    association :integration, factory: :quickbooks_integration
    customer
    organization { customer&.organization || integration&.organization || association(:organization) }
    type { "IntegrationCustomers::QuickbooksCustomer" }
    external_customer_id { SecureRandom.uuid }
    is_default { true }

    settings do
      {sync_with_provider: true}
    end
  end

  factory :hubspot_customer, class: "IntegrationCustomers::HubspotCustomer" do
    association :integration, factory: :hubspot_integration
    customer
    organization { customer&.organization || integration&.organization || association(:organization) }
    type { "IntegrationCustomers::HubspotCustomer" }
    external_customer_id { SecureRandom.uuid }
    category { "crm" }
    is_default { true }

    settings do
      {
        sync_with_provider: true,
        email: Faker::Internet.email,
        targeted_object: Integrations::HubspotIntegration::TARGETED_OBJECTS.sample
      }
    end
  end

  factory :salesforce_customer, class: "IntegrationCustomers::SalesforceCustomer" do
    association :integration, factory: :salesforce_integration
    customer
    organization { customer&.organization || integration&.organization || association(:organization) }
    type { "IntegrationCustomers::SalesforceCustomer" }
    external_customer_id { SecureRandom.uuid }
    category { "crm" }
    is_default { true }
    settings { {} }
  end
end
