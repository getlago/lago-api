# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Customers::Create do
  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:required_permissions) { "customers:create" }
  let(:organization) { membership.organization }
  let(:billing_entity) { create(:billing_entity, organization:) }
  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:tax) { create(:tax, organization:) }
  let(:mutation) do
    <<~GQL
      mutation($input: CreateCustomerInput!) {
        createCustomer(input: $input) {
          id
          name
          firstname
          lastname
          displayName
          customerType
          externalId
          city
          country
          paymentProvider
          providerCustomer { id, providerCustomerId providerPaymentMethods }
          currency
          taxIdentificationNumber
          timezone
          netPaymentTerm
          canEditAttributes
          invoiceGracePeriod
          finalizeZeroAmountInvoice
          billingConfiguration { 
            subscriptionInvoiceIssuingDateAnchor
            subscriptionInvoiceIssuingDateAdjustment
            documentLocale 
          }
          shippingAddress { addressLine1 city state }
          metadata { id, key, value, displayInInvoice }
          taxes { code }
          billingEntity { code }
        }
      }
    GQL
  end
  let(:body) do
    {
      object: "event",
      data: {url: "test.url"}
    }
  end

  let_it_be(:membership) { create_default(:membership) }

  before do
    stub_request(:post, "https://api.stripe.com/v1/checkout/sessions")
      .to_return(status: 200, body: body.to_json, headers: {})
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "customers:create"

  it "creates a customer" do
    stripe_provider

    result = execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permissions,
      query: mutation,
      variables: {
        input: {
          name: "John Doe Inc",
          firstname: "John",
          lastname: "Doe",
          customerType: "company",
          externalId: "john_doe_2",
          city: "London",
          country: "GB",
          paymentProvider: "stripe",
          taxIdentificationNumber: "123456789",
          currency: "EUR",
          netPaymentTerm: 30,
          finalizeZeroAmountInvoice: "skip",
          billingEntityCode: billing_entity.code,
          providerCustomer: {
            providerCustomerId: "cu_12345",
            providerPaymentMethods: ["card"]
          },
          billingConfiguration: {
            documentLocale: "fr",
            subscriptionInvoiceIssuingDateAnchor: "current_period_end",
            subscriptionInvoiceIssuingDateAdjustment: "keep_anchor"
          },
          shippingAddress: {
            addressLine1: "Test 12",
            zipcode: "102030",
            state: "test state",
            city: "Paris"
          },
          metadata: [
            {
              key: "manager",
              value: "John Doe",
              displayInInvoice: true
            }
          ],
          taxCodes: [tax.code]
        }
      }
    )

    result_data = result["data"]["createCustomer"]

    expect(result_data["id"]).to be_present
    expect(result_data["name"]).to eq("John Doe Inc")
    expect(result_data["firstname"]).to eq("John")
    expect(result_data["lastname"]).to eq("Doe")
    expect(result_data["displayName"]).to eq("John Doe Inc - John Doe")
    expect(result_data["customerType"]).to eq("company")
    expect(result_data["externalId"]).to eq("john_doe_2")
    expect(result_data["city"]).to eq("London")
    expect(result_data["country"]).to eq("GB")
    expect(result_data["currency"]).to eq("EUR")
    expect(result_data["taxIdentificationNumber"]).to eq("123456789")
    expect(result_data["paymentProvider"]).to eq("stripe")
    expect(result_data["providerCustomer"]["id"]).to be_present
    expect(result_data["providerCustomer"]["providerCustomerId"]).to eq("cu_12345")
    expect(result_data["providerCustomer"]["providerPaymentMethods"]).to eq(["card"])
    expect(result_data["invoiceGracePeriod"]).to be_nil
    expect(result_data["billingConfiguration"]["documentLocale"]).to eq("fr")
    expect(result_data["billingConfiguration"]["subscriptionInvoiceIssuingDateAnchor"]).to eq("current_period_end")
    expect(result_data["billingConfiguration"]["subscriptionInvoiceIssuingDateAdjustment"]).to eq("keep_anchor")
    expect(result_data["shippingAddress"]["addressLine1"]).to eq("Test 12")
    expect(result_data["shippingAddress"]["city"]).to eq("Paris")
    expect(result_data["shippingAddress"]["state"]).to eq("test state")
    expect(result_data["netPaymentTerm"]).to eq(30)
    expect(result_data["finalizeZeroAmountInvoice"]).to eq("skip")
    expect(result_data["metadata"].count).to eq(1)
    expect(result_data["metadata"][0]["value"]).to eq("John Doe")
    expect(result_data["taxes"][0]["code"]).to eq(tax.code)
    expect(result_data["billingEntity"]["code"]).to eq(billing_entity.code)
  end

  context "with a Fonoa link" do
    let(:fonoa_integration) { create(:fonoa_integration, organization:, code: "fonoa_prod") }

    before { fonoa_integration }

    it "creates the Fonoa link as the default tax connection" do
      perform_enqueued_jobs(only: IntegrationCustomers::CreateJob) do
        execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permissions,
          query: mutation,
          variables: {
            input: {
              name: "Acme",
              externalId: "acme_1",
              integrationCustomers: [{integrationType: "fonoa", integrationCode: "fonoa_prod", syncWithProvider: true}]
            }
          }
        )
      end

      customer = organization.customers.find_by!(external_id: "acme_1")
      expect(customer.integration_customers.sole).to have_attributes(
        type: "IntegrationCustomers::FonoaCustomer",
        integration: fonoa_integration,
        category: "tax",
        is_default: true,
        sync_with_provider: true
      )
      expect(customer.tax_customer).to eq(customer.integration_customers.sole)
    end
  end

  context "with an integration customer" do
    let(:integration) { create(:netsuite_integration, organization:, code: "netsuite_1") }

    it "creates the connection with the given code, defaulted for its category" do
      integration

      perform_enqueued_jobs(only: IntegrationCustomers::CreateJob) do
        execute_graphql(
          current_user: membership.user,
          current_organization: organization,
          permissions: required_permissions,
          query: mutation,
          variables: {
            input: {
              name: "Acme",
              externalId: "acme_1",
              integrationCustomers: [
                {
                  integrationType: "netsuite",
                  integrationCode: integration.code,
                  externalCustomerId: "ext_123",
                  code: "ns_eu"
                }
              ]
            }
          }
        )
      end

      connection = organization.customers.find_by(external_id: "acme_1").integration_customers.sole
      expect(connection.code).to eq("ns_eu")
      expect(connection.category).to eq("accounting")
      expect(connection.is_default).to be(true)
    end

    # The GraphQL enum lists every premium integration, not only those a customer can connect to.
    [nil, "progressive_billing"].each do |integration_type|
      context "with #{integration_type.inspect} as integration type" do
        it "returns a validation error without creating the customer" do
          result = execute_graphql(
            current_user: membership.user,
            current_organization: organization,
            permissions: required_permissions,
            query: mutation,
            variables: {
              input: {
                name: "Acme",
                externalId: "acme_1",
                integrationCustomers: [{integrationType: integration_type, integrationCode: integration.code}.compact]
              }
            }
          )

          expect_unprocessable_entity(result, details: {integrationType: ["value_is_invalid"]})
          expect(organization.customers.find_by(external_id: "acme_1")).to be_nil
        end
      end
    end
  end

  context "with premium feature", :premium do
    it "creates a customer" do
      stripe_provider

      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permissions,
        query: mutation,
        variables: {
          input: {
            name: "John Doe",
            externalId: "john_doe_2",
            city: "London",
            country: "GB",
            paymentProvider: "stripe",
            currency: "EUR",
            timezone: "TZ_EUROPE_PARIS",
            providerCustomer: {
              providerCustomerId: "cu_12345",
              providerPaymentMethods: ["card"]
            },
            invoiceGracePeriod: 2
          }
        }
      )

      result_data = result["data"]["createCustomer"]

      expect(result_data["timezone"]).to eq("TZ_EUROPE_PARIS")
      expect(result_data["invoiceGracePeriod"]).to eq(2)
    end
  end

  context "with the payment_provider_customers array" do
    let(:array_mutation) do
      <<~GQL
        mutation($input: CreateCustomerInput!) {
          createCustomer(input: $input) {
            id
            connectionStatus
            paymentProviderCustomers { id code isDefault }
          }
        }
      GQL
    end

    it "creates the connection declaratively" do
      stripe_provider

      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permissions,
        query: array_mutation,
        variables: {
          input: {
            name: "Array Inc",
            externalId: "array_inc",
            paymentProviderCustomers: [
              {code: "stripe_eu", paymentProvider: "stripe", providerCustomerId: "cu_12345", providerPaymentMethods: ["card"]}
            ]
          }
        }
      )

      expect(result["data"]["createCustomer"]).to be_present

      created = organization.customers.find_by(external_id: "array_inc")
      expect(created.payment_provider_customers.pluck(:code)).to eq(["stripe_eu"])
    end
  end

  context "with validation errors" do
    it "returns an error with validation messages" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permissions,
        query: mutation,
        variables: {
          input: {
            name: "John Doe",
            externalId: "john_doe_2",
            city: "London",
            country: 0
          }
        }
      )

      expect(result["errors"]).to be_present
    end
  end

  context "with payment_term" do
    let(:payment_term_mutation) do
      <<~GQL
        mutation($input: CreateCustomerInput!) {
          createCustomer(input: $input) {
            id
            paymentTerm { termType days dayOfMonth monthOffset }
          }
        }
      GQL
    end

    it "creates a customer with a payment term" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permissions,
        query: payment_term_mutation,
        variables: {
          input: {
            name: "Payment term customer",
            externalId: SecureRandom.uuid,
            paymentTerm: {termType: "net_end_of_month", days: 15}
          }
        }
      )

      payment_term = result["data"]["createCustomer"]["paymentTerm"]
      expect(payment_term["termType"]).to eq("net_end_of_month")
      expect(payment_term["days"]).to eq(15)

      customer = Customer.find(result["data"]["createCustomer"]["id"])
      expect(customer.payment_term).to eq("term_type" => "net_end_of_month", "days" => 15)
    end

    it "ignores non-applicable fields sent as null" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permissions,
        query: payment_term_mutation,
        variables: {
          input: {
            name: "Payment term customer",
            externalId: SecureRandom.uuid,
            paymentTerm: {termType: "net", days: 30, dayOfMonth: nil, monthOffset: nil}
          }
        }
      )

      expect(result["errors"]).to be_nil

      customer = Customer.find(result["data"]["createCustomer"]["id"])
      expect(customer.payment_term).to eq("term_type" => "net", "days" => 30)
    end
  end
end
