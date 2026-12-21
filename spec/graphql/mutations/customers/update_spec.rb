# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::Customers::Update do
  let(:required_permission) { "customers:update" }
  let(:customer) { create(:customer, organization:, legal_name: nil) }
  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:tax) { create(:tax, organization:) }
  let(:external_id) { SecureRandom.uuid }
  let(:invoice_custom_sections) { create_list(:invoice_custom_section, 2, organization:) }
  let(:mutation) do
    <<~GQL
      mutation($input: UpdateCustomerInput!) {
        updateCustomer(input: $input) {
          id
          name
          firstname
          lastname
          displayName
          customerType
          taxIdentificationNumber
          externalId
          paymentProvider
          currency
          timezone
          netPaymentTerm
          canEditAttributes
          invoiceGracePeriod
          finalizeZeroAmountInvoice
          billingEntity { code }
          providerCustomer { id, providerCustomerId, providerPaymentMethods }
          billingConfiguration { 
            id
            subscriptionInvoiceIssuingDateAnchor
            subscriptionInvoiceIssuingDateAdjustment
            documentLocale 
          }
          metadata { id, key, value, displayInInvoice }
          taxes { code }
          configurableInvoiceCustomSections { id }
        }
      }
    GQL
  end
  let(:body) do
    {
      object: "event",
      data: {}
    }
  end
  let(:input) do
    {
      id: customer.id,
      name: "Updated customer",
      firstname: "Updated firstname",
      lastname: "Updated lastname",
      customerType: "individual",
      taxIdentificationNumber: "2246",
      externalId: external_id,
      paymentProvider: "stripe",
      currency: "USD",
      netPaymentTerm: 3,
      finalizeZeroAmountInvoice: "skip",
      billingEntityCode: billing_entity.code,
      providerCustomer: {
        providerCustomerId: "cu_12345",
        providerPaymentMethods: %w[card sepa_debit]
      },
      billingConfiguration: {
        documentLocale: "fr",
        subscriptionInvoiceIssuingDateAnchor: "current_period_end",
        subscriptionInvoiceIssuingDateAdjustment: "keep_anchor"
      },
      metadata: [
        {
          key: "test-key",
          value: "value",
          displayInInvoice: true
        }
      ],
      taxCodes: [tax.code],
      configurableInvoiceCustomSectionIds: invoice_custom_sections.map(&:id)
    }
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create_default(:membership) }
  let_it_be(:billing_entity) { create_default(:billing_entity, organization:) }

  before do
    stub_request(:post, "https://api.stripe.com/v1/checkout/sessions")
      .to_return(status: 200, body: body.to_json, headers: {})

    allow(Stripe::Customer).to receive(:update).and_return(BaseService::Result.new)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", %w[customers:update]

  it "updates a customer" do
    stripe_provider

    result = execute_query(
      query: mutation,
      input:
    )

    result_data = result["data"]["updateCustomer"]

    expect(result_data["id"]).to be_present
    expect(result_data["name"]).to eq("Updated customer")
    expect(result_data["firstname"]).to eq("Updated firstname")
    expect(result_data["lastname"]).to eq("Updated lastname")
    expect(result_data["displayName"]).to eq("Updated customer - Updated firstname Updated lastname")
    expect(result_data["customerType"]).to eq("individual")
    expect(result_data["taxIdentificationNumber"]).to eq("2246")
    expect(result_data["externalId"]).to eq(external_id)
    expect(result_data["paymentProvider"]).to eq("stripe")
    expect(result_data["currency"]).to eq("USD")
    expect(result_data["timezone"]).to be_nil
    expect(result_data["netPaymentTerm"]).to eq(3)
    expect(result_data["finalizeZeroAmountInvoice"]).to eq("skip")
    expect(result_data["providerCustomer"]["id"]).to be_present
    expect(result_data["providerCustomer"]["providerCustomerId"]).to eq("cu_12345")
    expect(result_data["providerCustomer"]["providerPaymentMethods"]).to eq(%w[card sepa_debit])
    expect(result_data["invoiceGracePeriod"]).to be_nil
    expect(result_data["billingConfiguration"]["documentLocale"]).to eq("fr")
    expect(result_data["billingConfiguration"]["id"]).to eq("#{customer.id}-c0nf")
    expect(result_data["billingConfiguration"]["subscriptionInvoiceIssuingDateAnchor"]).to eq("current_period_end")
    expect(result_data["billingConfiguration"]["subscriptionInvoiceIssuingDateAdjustment"]).to eq("keep_anchor")
    expect(result_data["metadata"][0]["key"]).to eq("test-key")
    expect(result_data["taxes"][0]["code"]).to eq(tax.code)
    expect(result_data["configurableInvoiceCustomSections"]).to match_array(invoice_custom_sections.map { |section| {"id" => section.id} })
    expect(result_data["billingEntity"]["code"]).to eq(billing_entity.code)
  end

  context "when replacing the payment provider" do
    let(:customer) { create(:customer, :with_stripe_payment_provider, organization:) }
    let(:old_provider_customer) { customer.stripe_customer }
    let(:payment_method) { create(:payment_method, payment_provider_customer: old_provider_customer) }
    let(:provider) { create(:gocardless_provider, organization:) }
    let(:input) { {id: customer.id, externalId: customer.external_id, paymentProvider: "gocardless", paymentProviderCode: provider.code} }

    before { payment_method }

    it "keeps the existing payment methods" do
      result = execute_query(query: mutation, input:)

      expect(result["errors"]).to be_nil
      expect(result.dig("data", "updateCustomer", "paymentProvider")).to eq("gocardless")
      expect(payment_method.reload).not_to be_discarded
      expect(payment_method).to be_is_default
      expect(old_provider_customer.reload).not_to be_discarded
    end
  end

  context "when stripe customer does not exist" do
    before do
      stripe_provider

      allow(Stripe::Customer).to receive(:update)
        .and_raise(Stripe::InvalidRequestError.new("No such customer: 'cus_invalid'", nil, code: "resource_missing"))
    end

    it "returns a third party error" do
      result = execute_query(
        query: mutation,
        input: input.merge(
          providerCustomer: {providerCustomerId: "cus_invalid"}
        )
      )

      expect(result["errors"].first["extensions"]["status"]).to eq(422)
      expect(result["errors"].first["extensions"]["code"]).to eq("third_party_error")
    end
  end

  context "with an applied dunning campaign", :premium do
    let(:dunning_campaign_mutation) do
      <<~GQL
        mutation($input: UpdateCustomerInput!) {
          updateCustomer(input: $input) {
            id
            appliedDunningCampaign { id }
          }
        }
      GQL
    end
    let(:organization) { create(:organization, premium_integrations: ["auto_dunning"]) }
    let(:dunning_campaign) { create(:dunning_campaign, organization:) }

    it "applies a dunning campaign of the organization" do
      result = execute_query(
        query: dunning_campaign_mutation,
        input: {id: customer.id, externalId: customer.external_id, appliedDunningCampaignId: dunning_campaign.id}
      )

      expect(result["data"]["updateCustomer"]["appliedDunningCampaign"]["id"]).to eq(dunning_campaign.id)
    end

    context "when the dunning campaign belongs to another organization" do
      let(:dunning_campaign) { create(:dunning_campaign, organization: create(:organization)) }

      it "returns an error and does not apply the campaign" do
        result = nil

        expect {
          result = execute_query(
            query: dunning_campaign_mutation,
            input: {id: customer.id, externalId: customer.external_id, appliedDunningCampaignId: dunning_campaign.id}
          )
        }.not_to change { customer.reload.applied_dunning_campaign_id }

        expect_graphql_error(result:, message: "Resource not found")
      end
    end
  end

  context "with premium feature", :premium do
    it "updates a customer" do
      result = execute_query(
        query: mutation,
        input: {
          id: customer.id,
          externalId: SecureRandom.uuid,
          name: "Updated customer",
          timezone: "TZ_EUROPE_PARIS",
          invoiceGracePeriod: 2
        }
      )

      result_data = result["data"]["updateCustomer"]

      expect(result_data["timezone"]).to eq("TZ_EUROPE_PARIS")
      expect(result_data["invoiceGracePeriod"]).to eq(2)
    end
  end

  context "when user can update customers", :premium do
    it "updates a customer" do
      result = execute_query(
        query: mutation,
        input: input.merge({
          invoiceGracePeriod: 2,
          timezone: "TZ_EUROPE_PARIS"
        })
      )

      result_data = result["data"]["updateCustomer"]

      # What should have changed
      expect(result_data["id"]).to be_present
      expect(result_data["taxes"][0]["code"]).to eq(tax.code)
      expect(result_data["netPaymentTerm"]).to eq(3)
      expect(result_data["invoiceGracePeriod"]).to eq 2
      expect(result_data["billingConfiguration"]["documentLocale"]).to eq("fr")
      expect(result_data["name"]).to eq("Updated customer")
      expect(result_data["taxIdentificationNumber"]).to eq("2246")
      expect(result_data["externalId"]).to eq(external_id)
      expect(result_data["paymentProvider"]).to eq("stripe")
      expect(result_data["currency"]).to eq("USD")
      expect(result_data["timezone"]).to eq("TZ_EUROPE_PARIS")
      expect(result_data["providerCustomer"]).to be_present
      expect(result_data["metadata"]).to be_present
    end
  end

  context "with a Fonoa link" do
    let(:fonoa_integration) { create(:fonoa_integration, organization:, code: "fonoa_prod") }
    let(:mutation) do
      <<~GQL
        mutation($input: UpdateCustomerInput!) {
          updateCustomer(input: $input) {
            id
            integrationCustomers {
              ... on FonoaCustomer {
                id
                integrationType
                integrationCode
                category
                isDefault
                syncWithProvider
              }
            }
          }
        }
      GQL
    end
    let(:input) do
      {
        id: customer.id,
        externalId: customer.external_id,
        name: customer.name,
        integrationCustomers: [fonoa_input]
      }
    end
    let(:fonoa_input) { {integrationType: "fonoa", integrationCode: "fonoa_prod", syncWithProvider: true} }

    before { fonoa_integration }

    it "creates the Fonoa link" do
      perform_enqueued_jobs(only: IntegrationCustomers::CreateJob) { execute_query(query: mutation, input:) }

      expect(customer.integration_customers.sole).to have_attributes(
        type: "IntegrationCustomers::FonoaCustomer",
        integration: fonoa_integration,
        category: "tax",
        is_default: true,
        sync_with_provider: true
      )
    end

    context "when the customer has the link" do
      let(:fonoa_customer) do
        create(:fonoa_customer, customer:, integration: fonoa_integration, external_customer_id: nil, is_default: true)
      end
      let(:fonoa_input) { {id: fonoa_customer.id, integrationType: "fonoa", integrationCode: "fonoa_prod", syncWithProvider: true} }

      it "keeps the link and returns it" do
        result = execute_query(query: mutation, input:)

        expect(result["data"]["updateCustomer"]["integrationCustomers"]).to eq(
          [
            {
              "id" => fonoa_customer.id,
              "integrationType" => "fonoa",
              "integrationCode" => "fonoa_prod",
              "category" => "tax",
              "isDefault" => true,
              "syncWithProvider" => true
            }
          ]
        )
        expect(customer.integration_customers.reload).to eq([fonoa_customer])
      end
    end
  end

  # The GraphQL enum lists every premium integration, not only those a customer can connect to.
  [nil, "progressive_billing"].each do |integration_type|
    context "with #{integration_type.inspect} as integration type" do
      let(:integration_customer) { create(:netsuite_customer, customer:) }
      let(:input) do
        {
          id: customer.id,
          externalId: customer.external_id,
          name: "Must not change",
          integrationCustomers: [{integrationType: integration_type, integrationCode: integration_customer.integration.code}.compact]
        }
      end

      before { integration_customer }

      it "returns a validation error without modifying the customer or its integrations" do
        result = execute_query(query: mutation, input:)

        expect_unprocessable_entity(result, details: {integrationType: ["value_is_invalid"]})
        expect(customer.reload.name).not_to eq("Must not change")
        expect(customer.integration_customers).to eq([integration_customer])
      end
    end
  end

  context "with the payment_provider_customers array" do
    let(:array_mutation) do
      <<~GQL
        mutation($input: UpdateCustomerInput!) {
          updateCustomer(input: $input) {
            id
            connectionStatus
            paymentProviderCustomers { id code isDefault }
          }
        }
      GQL
    end

    let!(:existing_connection) { create(:stripe_customer, customer:, code: "stripe_eu", is_default: true) }

    it "reconciles the connections declaratively and discards the omitted one" do
      result = execute_query(
        query: array_mutation,
        input: {
          id: customer.id,
          externalId: customer.external_id,
          paymentProviderCustomers: [
            {code: "lago_manual"}
          ]
        }
      )

      result_data = result["data"]["updateCustomer"]

      expect(result_data["paymentProviderCustomers"].map { |c| c["code"] }).to eq(["lago_manual"])
      expect(existing_connection.reload).to be_discarded
    end
  end

  context "when a Stripe customer replaces customer_balance" do
    let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: stripe_provider.code) }
    let(:funding_section) do
      create(:invoice_custom_section, :system_generated, organization:, code: "funding_instructions_#{customer.id}")
    end
    let(:manual_section) { create(:invoice_custom_section, organization:) }
    let(:provider_customer) do
      create(
        :stripe_customer,
        customer:,
        payment_provider: stripe_provider,
        provider_customer_id: "cus_funding",
        provider_payment_methods: %w[customer_balance]
      )
    end

    before do
      provider_customer
      create(:customer_applied_invoice_custom_section, organization:, customer:, invoice_custom_section: funding_section)
      create(:customer_applied_invoice_custom_section, organization:, customer:, invoice_custom_section: manual_section)
    end

    context "with the payment_provider_customers array" do
      let(:array_mutation) do
        <<~GQL
          mutation($input: UpdateCustomerInput!) {
            updateCustomer(input: $input) {
              id
              paymentProviderCustomers { id providerPaymentMethods }
            }
          }
        GQL
      end

      it "detaches the funding instructions section and keeps the manual one" do
        result = execute_query(
          query: array_mutation,
          input: {
            id: customer.id,
            externalId: customer.external_id,
            paymentProviderCustomers: [
              {
                id: provider_customer.id,
                providerCustomerId: "cus_funding",
                providerPaymentMethods: %w[sepa_debit card]
              }
            ]
          }
        )

        expect(result["errors"]).to be_nil
        expect(result["data"]["updateCustomer"]["paymentProviderCustomers"])
          .to eq([{"id" => provider_customer.id, "providerPaymentMethods" => %w[sepa_debit card]}])
        expect(customer.reload.system_generated_invoice_custom_sections).to be_empty
        expect(customer.manual_selected_invoice_custom_sections).to eq([manual_section])
        expect(InvoiceCustomSection.find_by(id: funding_section.id)).to be_present
      end
    end

    context "with the legacy provider customer" do
      let(:provider_payment_methods) { %w[sepa_debit card] }
      let(:legacy_input) do
        {
          id: customer.id,
          externalId: customer.external_id,
          paymentProvider: "stripe",
          paymentProviderCode: stripe_provider.code,
          providerCustomer: {providerCustomerId: "cus_funding", providerPaymentMethods: provider_payment_methods}
        }
      end

      it "detaches the funding instructions section and keeps the manual one" do
        result = execute_query(query: mutation, input: legacy_input)

        expect(result["errors"]).to be_nil
        expect(result["data"]["updateCustomer"]["providerCustomer"]["providerPaymentMethods"]).to eq(%w[sepa_debit card])
        expect(customer.reload.system_generated_invoice_custom_sections).to be_empty
        expect(customer.manual_selected_invoice_custom_sections).to eq([manual_section])
        expect(InvoiceCustomSection.find_by(id: funding_section.id)).to be_present
      end

      context "when the payment methods keep customer_balance" do
        let(:provider_payment_methods) { %w[customer_balance] }

        it "keeps the funding instructions section attached" do
          result = execute_query(query: mutation, input: legacy_input)

          expect(result["errors"]).to be_nil
          expect(customer.reload.system_generated_invoice_custom_sections).to eq([funding_section])
          expect(customer.manual_selected_invoice_custom_sections).to eq([manual_section])
        end
      end
    end
  end

  context "with payment_term" do
    let(:payment_term_mutation) do
      <<~GQL
        mutation($input: UpdateCustomerInput!) {
          updateCustomer(input: $input) {
            id
            paymentTerm { termType days dayOfMonth monthOffset }
          }
        }
      GQL
    end

    def update_payment_term(payment_term, **extra_input)
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query: payment_term_mutation,
        variables: {input: {id: customer.id, externalId: customer.external_id, paymentTerm: payment_term, **extra_input}}
      )
    end

    it "sets the payment term" do
      result = update_payment_term({termType: "day_of_month", dayOfMonth: 15})

      payment_term = result["data"]["updateCustomer"]["paymentTerm"]
      expect(payment_term["termType"]).to eq("day_of_month")
      expect(payment_term["dayOfMonth"]).to eq(15)
      expect(payment_term["monthOffset"]).to eq(1)
      expect(customer.reload.payment_term).to eq("term_type" => "day_of_month", "day_of_month" => 15, "month_offset" => 1)
    end

    it "clears the payment term when null is sent" do
      customer.update!(payment_term: {term_type: "net", days: 30})

      result = update_payment_term(nil)

      expect(result["data"]["updateCustomer"]["paymentTerm"]).to be_nil
      expect(customer.reload.payment_term).to be_nil
    end

    it "clears both fields when null is sent alongside a legacy alias" do
      customer.update!(payment_term: {term_type: "net", days: 30}, net_payment_term: 30)

      response = update_payment_term(nil, netPaymentTerm: 20)

      expect(response["errors"]).to be_nil
      expect(response.dig("data", "updateCustomer", "paymentTerm")).to be_nil
      expect(customer.reload).to have_attributes(payment_term: nil, net_payment_term: nil)
    end

    it "rejects an invalid payment term" do
      result = update_payment_term({termType: "net", days: -1})

      expect_unprocessable_entity(result)
      expect(customer.reload.payment_term).to be_nil
    end

    it "lets payment_term win over a conflicting alias" do
      customer.update!(payment_term: {term_type: "net", days: 10}, net_payment_term: 10)

      response = update_payment_term({termType: "net", days: 30}, netPaymentTerm: 60)

      expect(response["errors"]).to be_nil
      expect(response.dig("data", "updateCustomer", "paymentTerm", "days")).to eq(30)
      expect(customer.reload).to have_attributes(payment_term: {"term_type" => "net", "days" => 30}, net_payment_term: 30)
    end

    it "accepts a null alias echoed back with a structured term" do
      response = update_payment_term({termType: "end_of_month"}, netPaymentTerm: nil)

      expect(response["errors"]).to be_nil
      expect(response.dig("data", "updateCustomer", "paymentTerm", "termType")).to eq("end_of_month")
      expect(customer.reload.net_payment_term).to be_nil
    end

    it "keeps existing draft invoice terms and due dates unchanged" do
      draft = create(:invoice, :draft, customer:, organization:, payment_term: {term_type: "net", days: 30}, net_payment_term: 30)
      original_due_date = draft.payment_due_date

      response = update_payment_term({termType: "end_of_month"})

      expect(response["errors"]).to be_nil
      expect(draft.reload.payment_due_date).to eq(original_due_date)
      expect(draft.payment_term).to eq("term_type" => "net", "days" => 30)
    end
  end
end
