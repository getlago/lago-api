# frozen_string_literal: true

FactoryBot.define do
  factory :netsuite_integration, class: "Integrations::NetsuiteIntegration" do
    organization
    type { "Integrations::NetsuiteIntegration" }
    code { "netsuite_#{SecureRandom.uuid}" }
    name { "Accounting integration 1" }

    secrets do
      {connection_id: SecureRandom.uuid, client_secret: SecureRandom.uuid}.to_json
    end

    settings do
      {account_id: "acc_12345", client_id: "cli_12345", script_endpoint_url: Faker::Internet.url, legacy_script: false}
    end
  end

  factory :okta_integration, class: "Integrations::OktaIntegration" do
    organization
    type { "Integrations::OktaIntegration" }
    code { "okta" }
    name { "Okta Integration" }

    settings do
      {client_id: SecureRandom.uuid, domain: "foo.test", organization_name: "Foobar"}
    end

    secrets do
      {client_secret: SecureRandom.uuid}.to_json
    end
  end

  factory :entra_id_integration, class: "Integrations::EntraIdIntegration" do
    organization
    type { "Integrations::EntraIdIntegration" }
    code { "entra_id" }
    name { "Entra ID Integration" }

    settings do
      {client_id: SecureRandom.uuid, domain: "foo.test", tenant_id: SecureRandom.uuid}
    end

    secrets do
      {client_secret: SecureRandom.uuid}.to_json
    end
  end

  factory :anrok_integration, class: "Integrations::AnrokIntegration" do
    organization
    type { "Integrations::AnrokIntegration" }
    code { "anrok" }
    name { "Anrok Integration" }

    secrets do
      {connection_id: SecureRandom.uuid, api_key: SecureRandom.uuid}.to_json
    end
  end

  factory :avalara_integration, class: "Integrations::AvalaraIntegration" do
    organization
    type { "Integrations::AvalaraIntegration" }
    code { "avalara" }
    name { "Avalara Integration" }

    settings do
      {account_id: SecureRandom.uuid, company_code: "DEFAULT"}
    end

    secrets do
      {connection_id: SecureRandom.uuid, license_key: SecureRandom.uuid}.to_json
    end
  end

  factory :fonoa_integration, class: "Integrations::FonoaIntegration" do
    organization
    type { "Integrations::FonoaIntegration" }
    code { "fonoa" }
    name { "Fonoa Integration" }

    settings do
      {environment: "test", lookup_enabled: false}
    end

    secrets do
      {api_key: SecureRandom.uuid}.to_json
    end
  end

  factory :xero_integration, class: "Integrations::XeroIntegration" do
    organization
    type { "Integrations::XeroIntegration" }
    code { "xero" }
    name { "Xero Integration" }

    secrets do
      {connection_id: SecureRandom.uuid}.to_json
    end
  end

  factory :quickbooks_integration, class: "Integrations::QuickbooksIntegration" do
    organization
    type { "Integrations::QuickbooksIntegration" }
    code { "quickbooks" }
    name { "QuickBooks Integration" }

    secrets do
      {connection_id: "quickbooks-test-connection"}.to_json
    end

    settings do
      {realm_id: "1234567890", sandbox: false, sync_invoices: false, sync_credit_notes: false, sync_payments: false}
    end
  end

  factory :hubspot_integration, class: "Integrations::HubspotIntegration" do
    organization
    type { "Integrations::HubspotIntegration" }
    code { "hubspot" }
    name { "Hubspot Integration" }

    settings do
      {
        default_targeted_object: "companies",
        sync_subscriptions: true,
        sync_invoices: true,
        subscriptions_object_type_id: Faker::Number.number(digits: 2),
        invoices_object_type_id: Faker::Number.number(digits: 2),
        companies_properties_version: 1,
        contacts_properties_version: 1,
        subscriptions_properties_version: 1,
        invoices_properties_version: 1
      }
    end

    secrets do
      {connection_id: SecureRandom.uuid}.to_json
    end
  end

  factory :salesforce_integration, class: "Integrations::SalesforceIntegration" do
    organization
    type { "Integrations::SalesforceIntegration" }
    code { "salesforce" }
    name { "Salesforce Integration" }

    settings do
      {instance_id: SecureRandom.uuid}
    end
  end

  factory :agent_storefront_integration, class: "Integrations::AgentStorefrontIntegration" do
    organization
    type { "Integrations::AgentStorefrontIntegration" }
    code { "agent_storefront" }
    name { "Agent Storefront" }

    transient do
      stripe_provider { association(:stripe_provider, organization:, strategy: :create) }
    end

    settings do
      {payment_provider_code: stripe_provider.code, scope: "#{code}:use"}
    end
  end

  factory :stripe_invoicing_integration, class: "Integrations::StripeInvoicingIntegration" do
    organization
    type { "Integrations::StripeInvoicingIntegration" }
    code { "stripe-invoicing-#{stripe_provider.id}" }
    name { stripe_provider.name }

    transient do
      stripe_provider { association(:stripe_provider, organization:, strategy: :create) }
    end

    settings do
      {payment_provider_id: stripe_provider.id}
    end
  end
end
