# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::Customers::Object do
  subject { described_class }

  let_it_be(:user) { create_default(:user) }
  let_it_be(:organization) { create_default(:organization) }

  it do
    expect(subject).to have_field(:id).of_type("ID!")
    expect(subject).to have_field(:billing_entity).of_type("BillingEntity!")

    expect(subject).to have_field(:account_type).of_type("CustomerAccountTypeEnum!")
    expect(subject).to have_field(:customer_type).of_type(Types::Customers::CustomerTypeEnum)
    expect(subject).to have_field(:display_name).of_type("String!")
    expect(subject).to have_field(:external_id).of_type("String!")
    expect(subject).to have_field(:firstname).of_type("String")
    expect(subject).to have_field(:lastname).of_type("String")
    expect(subject).to have_field(:name).of_type("String")
    expect(subject).to have_field(:sequential_id).of_type("String!")
    expect(subject).to have_field(:slug).of_type("String!")

    expect(subject).to have_field(:address_line1).of_type("String")
    expect(subject).to have_field(:address_line2).of_type("String")

    expect(subject).to have_field(:applicable_timezone).of_type("TimezoneEnum!")
    expect(subject).to have_field(:city).of_type("String")
    expect(subject).to have_field(:country).of_type("CountryCode")
    expect(subject).to have_field(:currency).of_type("CurrencyEnum")
    expect(subject).to have_field(:email).of_type("String")
    expect(subject).to have_field(:external_salesforce_id).of_type("String")
    expect(subject).to have_field(:invoice_grace_period).of_type("Int")
    expect(subject).to have_field(:legal_name).of_type("String")
    expect(subject).to have_field(:legal_number).of_type("String")
    expect(subject).to have_field(:logo_url).of_type("String")
    expect(subject).to have_field(:net_payment_term).of_type("Int")
    expect(subject).to have_field(:payment_term).of_type("PaymentTerm")
    expect(subject).to have_field(:payment_provider).of_type("ProviderTypeEnum")
    expect(subject).to have_field(:payment_provider_code).of_type("String")
    expect(subject).to have_field(:phone).of_type("String")
    expect(subject).to have_field(:state).of_type("String")
    expect(subject).to have_field(:tax_identification_number).of_type("String")
    expect(subject).to have_field(:timezone).of_type("TimezoneEnum")
    expect(subject).to have_field(:url).of_type("String")
    expect(subject).to have_field(:x402_agent_address).of_type("String")
    expect(subject).to have_field(:zipcode).of_type("String")

    expect(subject).to have_field(:metadata).of_type("[CustomerMetadata!]")

    expect(subject).to have_field(:billing_configuration).of_type("CustomerBillingConfiguration")

    expect(subject).to have_field(:shipping_address).of_type("CustomerAddress")

    expect(subject).to have_field(:anrok_customer).of_type("AnrokCustomer")
    expect(subject).to have_field(:avalara_customer).of_type("AvalaraCustomer")
    expect(subject).to have_field(:hubspot_customer).of_type("HubspotCustomer")
    expect(subject).to have_field(:netsuite_customer).of_type("NetsuiteCustomer")
    expect(subject).to have_field(:salesforce_customer).of_type("SalesforceCustomer")
    expect(subject).to have_field(:provider_customer).of_type("ProviderCustomer")
    expect(subject).to have_field(:payment_provider_customers).of_type("[ProviderCustomer!]!")
    expect(subject).to have_field(:connection_status).of_type("PaymentProviderConnectionStatusEnum!")
    expect(subject).to have_field(:integration_customers).of_type("[IntegrationCustomer!]!")
    expect(subject).to have_field(:subscriptions).of_type("[Subscription!]!")
    expect(subject).to have_field(:xero_customer).of_type("XeroCustomer")

    expect(subject).to have_field(:invoices).of_type("[Invoice!]")

    expect(subject).to have_field(:activity_logs).of_type("[ActivityLog!]").with_permission("audit_logs:view")
    expect(subject).to have_field(:applied_add_ons).of_type("[AppliedAddOn!]")
    expect(subject).to have_field(:applied_coupons).of_type("[AppliedCoupon!]")
    expect(subject).to have_field(:taxes).of_type("[Tax!]")

    expect(subject).to have_field(:credit_notes).of_type("[CreditNote!]")

    expect(subject).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:deleted_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:updated_at).of_type("ISO8601DateTime!")

    expect(subject).to have_field(:active_contracts_count).of_type("Int!")
    expect(subject).to have_field(:active_subscriptions_count).of_type("Int!")
    expect(subject).to have_field(:credit_notes_balance_amount_cents).of_type("BigInt!")
    expect(subject).to have_field(:credit_notes_balances).of_type("[CustomerCreditNotesBalance!]!")
    expect(subject).to have_field(:credit_notes_credits_available_count).of_type("Int!")
    expect(subject).to have_field(:has_active_wallet).of_type("Boolean!")
    expect(subject).to have_field(:has_credit_notes).of_type("Boolean!")
    expect(subject).to have_field(:has_overdue_invoices).of_type("Boolean!")
    expect(subject).to have_field(:overdue_balances).of_type("[CustomerOverdueBalance!]!")

    expect(subject).to have_field(:can_edit_attributes).of_type("Boolean!")
    expect(subject).to have_field(:finalize_zero_amount_invoice).of_type("FinalizeZeroAmountInvoiceEnum")

    expect(subject).to have_field(:applied_dunning_campaign).of_type("DunningCampaign")
    expect(subject).to have_field(:exclude_from_dunning_campaign).of_type("Boolean!")
    expect(subject).to have_field(:last_dunning_campaign_attempt).of_type("Int!")
    expect(subject).to have_field(:last_dunning_campaign_attempt_at).of_type("ISO8601DateTime")
    expect(subject).to have_field(:configurable_invoice_custom_sections).of_type("[InvoiceCustomSection!]")

    expect(subject).to have_field(:error_details).of_type("[ErrorDetail!]")
  end

  describe "credit_notes_balances grouping" do
    let(:required_permission) { "customers:view" }
    let(:query) do
      <<~GQL
        query($customerId: ID!) {
          customer(id: $customerId) {
            creditNotesBalances {
              currency
              billingEntityId
              amountCents
              creditsAvailableCount
            }
          }
        }
      GQL
    end

    let_it_be(:membership) { create_default(:membership) }
    let_it_be(:customer) { create_default(:customer, organization:) }
    let_it_be(:billing_entity_a) { create(:billing_entity, organization:) }
    let_it_be(:billing_entity_b) { create(:billing_entity, organization:) }

    def execute
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: customer.id}
      ).dig("data", "customer", "creditNotesBalances")
    end

    context "with a single (currency, billing entity) bucket" do
      before do
        invoice = create(:invoice, customer:, organization:, billing_entity: billing_entity_a)
        create(:credit_note, customer:, organization:, invoice:,
          total_amount_currency: "EUR", balance_amount_cents: 100, credit_amount_cents: 100)
        create(:credit_note, customer:, organization:, invoice:,
          total_amount_currency: "EUR", balance_amount_cents: 50, credit_amount_cents: 50)
      end

      it "returns one row aggregating both credit notes" do
        expect(execute).to match_array([
          {
            "currency" => "EUR",
            "billingEntityId" => billing_entity_a.id,
            "amountCents" => "150",
            "creditsAvailableCount" => 2
          }
        ])
      end
    end

    context "with multiple currencies under one billing entity" do
      before do
        invoice_eur = create(:invoice, customer:, organization:, billing_entity: billing_entity_a)
        invoice_usd = create(:invoice, customer:, organization:, billing_entity: billing_entity_a)
        create(:credit_note, customer:, organization:, invoice: invoice_eur,
          total_amount_currency: "EUR", balance_amount_cents: 100, credit_amount_cents: 100)
        create(:credit_note, customer:, organization:, invoice: invoice_usd,
          total_amount_currency: "USD", balance_amount_cents: 200, credit_amount_cents: 200)
      end

      it "returns one row per currency for the same billing entity" do
        expect(execute).to match_array([
          {"currency" => "EUR", "billingEntityId" => billing_entity_a.id, "amountCents" => "100", "creditsAvailableCount" => 1},
          {"currency" => "USD", "billingEntityId" => billing_entity_a.id, "amountCents" => "200", "creditsAvailableCount" => 1}
        ])
      end
    end

    context "with multiple billing entities under one currency" do
      before do
        invoice_a = create(:invoice, customer:, organization:, billing_entity: billing_entity_a)
        invoice_b = create(:invoice, customer:, organization:, billing_entity: billing_entity_b)
        create(:credit_note, customer:, organization:, invoice: invoice_a,
          total_amount_currency: "EUR", balance_amount_cents: 100, credit_amount_cents: 100)
        create(:credit_note, customer:, organization:, invoice: invoice_b,
          total_amount_currency: "EUR", balance_amount_cents: 400, credit_amount_cents: 400)
      end

      it "returns one row per billing entity for the same currency" do
        expect(execute).to match_array([
          {"currency" => "EUR", "billingEntityId" => billing_entity_a.id, "amountCents" => "100", "creditsAvailableCount" => 1},
          {"currency" => "EUR", "billingEntityId" => billing_entity_b.id, "amountCents" => "400", "creditsAvailableCount" => 1}
        ])
      end
    end

    context "with multiple currencies and billing entities combined" do
      before do
        invoice_eur_a = create(:invoice, customer:, organization:, billing_entity: billing_entity_a)
        invoice_usd_a = create(:invoice, customer:, organization:, billing_entity: billing_entity_a)
        invoice_eur_b = create(:invoice, customer:, organization:, billing_entity: billing_entity_b)
        create(:credit_note, customer:, organization:, invoice: invoice_eur_a,
          total_amount_currency: "EUR", balance_amount_cents: 100, credit_amount_cents: 100)
        create(:credit_note, customer:, organization:, invoice: invoice_usd_a,
          total_amount_currency: "USD", balance_amount_cents: 200, credit_amount_cents: 200)
        create(:credit_note, customer:, organization:, invoice: invoice_eur_b,
          total_amount_currency: "EUR", balance_amount_cents: 400, credit_amount_cents: 400)
      end

      it "returns one row per (currency, billing entity) pair" do
        expect(execute).to match_array([
          {"currency" => "EUR", "billingEntityId" => billing_entity_a.id, "amountCents" => "100", "creditsAvailableCount" => 1},
          {"currency" => "USD", "billingEntityId" => billing_entity_a.id, "amountCents" => "200", "creditsAvailableCount" => 1},
          {"currency" => "EUR", "billingEntityId" => billing_entity_b.id, "amountCents" => "400", "creditsAvailableCount" => 1}
        ])
      end
    end

    context "with a fully-consumed credit (zero balance, positive credit amount)" do
      before do
        invoice = create(:invoice, customer:, organization:, billing_entity: billing_entity_a)
        create(:credit_note, customer:, organization:, invoice:,
          total_amount_currency: "EUR", balance_amount_cents: 0, credit_amount_cents: 500)
      end

      it "still returns the bucket so the FE can render the 'credited' subtitle" do
        expect(execute).to match_array([
          {"currency" => "EUR", "billingEntityId" => billing_entity_a.id, "amountCents" => "0", "creditsAvailableCount" => 1}
        ])
      end
    end

    context "when the customer has no finalized credit notes" do
      it "returns an empty array" do
        expect(execute).to eq([])
      end
    end
  end

  describe "providerCustomer" do
    let(:required_permission) { "customers:view" }
    let(:membership) { create(:membership) }
    let(:organization) { membership.organization }
    let(:customer) { create(:customer, organization:) }
    let(:stripe_provider) { create(:stripe_provider, organization:) }

    let(:query) do
      <<~GQL
        query($customerId: ID!) {
          customer(id: $customerId) {
            providerCustomer {
              id
              paymentMethods { collection { id } }
            }
          }
        }
      GQL
    end

    def execute
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: [required_permission, "payment_methods:view"],
        query:,
        variables: {customerId: customer.id}
      ).dig("data", "customer", "providerCustomer")
    end

    context "with multi_connection" do
      before { organization.update!(feature_flags: ["multi_connection"]) }

      context "when the customer has a default connection but no payment_provider" do
        let(:default_connection) do
          create(:stripe_customer, customer:, payment_provider: stripe_provider, is_default: true)
        end
        let!(:payment_method) do
          create(:payment_method, customer:, payment_provider_customer: default_connection, payment_provider: stripe_provider)
        end

        before do
          create(:gocardless_customer, customer:, payment_provider: create(:gocardless_provider, organization:), is_default: false)
        end

        it "returns the default connection with its payment methods" do
          data = execute

          expect(data["id"]).to eq(default_connection.id)
          expect(data["paymentMethods"]["collection"].map { |m| m["id"] }).to eq([payment_method.id])
        end
      end

      context "when the customer has no default connection" do
        it "returns nil" do
          expect(execute).to be_nil
        end
      end
    end

    context "without multi_connection" do
      let!(:stripe_customer) { create(:stripe_customer, customer:, payment_provider: stripe_provider) }

      before { customer.update!(payment_provider: "stripe", payment_provider_code: stripe_provider.code) }

      it "returns the connection of the customer's payment provider" do
        expect(execute["id"]).to eq(stripe_customer.id)
      end
    end
  end

  describe "paymentProviderCustomers list" do
    let(:required_permission) { "customers:view" }
    let(:membership) { create(:membership) }
    let(:organization) { membership.organization }
    let(:customer) { create(:customer, organization:) }

    let(:query) do
      <<~GQL
        query($customerId: ID!) {
          customer(id: $customerId) {
            connectionStatus
            paymentProviderCustomers { id code isDefault }
          }
        }
      GQL
    end

    def execute
      execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: required_permission,
        query:,
        variables: {customerId: customer.id}
      ).dig("data", "customer")
    end

    context "when the customer has no payment connection" do
      it "returns an empty list and not_connected status" do
        data = execute

        expect(data["connectionStatus"]).to eq("not_connected")
        expect(data["paymentProviderCustomers"]).to be_empty
      end
    end

    context "when the customer has a default provider connection" do
      before { create(:stripe_customer, customer:, code: "stripe_eu", is_default: true) }

      it "returns the real connection" do
        data = execute

        expect(data["connectionStatus"]).to eq("connected")
        expect(data["paymentProviderCustomers"].map { |c| c["code"] }).to eq(["stripe_eu"])
      end
    end

    context "when the customer has a persisted manual connection" do
      before { create(:manual_payment_provider_customer, customer:, is_default: true) }

      it "returns the persisted manual row without duplicating it" do
        data = execute

        expect(data["connectionStatus"]).to eq("manual")
        expect(data["paymentProviderCustomers"].map { |c| c["code"] }).to eq(["lago_manual"])
        expect(data["paymentProviderCustomers"].first["isDefault"]).to be(true)
      end
    end
  end
end
