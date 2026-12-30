# frozen_string_literal: true

require "rails_helper"

RSpec.describe Customers::CreateService do
  subject(:result) { described_class.call(**create_args) }

  let(:billing_entity) { create(:billing_entity) }
  let(:organization) { billing_entity.organization }
  let(:external_id) { SecureRandom.uuid }

  let(:create_args) do
    {
      organization_id: organization.id,
      external_id:,
      name: "Foo Bar",
      currency: "EUR",
      timezone: "Europe/Paris",
      invoice_grace_period: 2,
      billing_configuration: {
        subscription_invoice_issuing_date_anchor: "current_period_end",
        subscription_invoice_issuing_date_adjustment: "keep_anchor"
      },
      shipping_address: {
        address_line1: "line1",
        address_line2: "line2",
        city: "Paris",
        zipcode: "123456",
        state: "foobar",
        country: "FR"
      }
    }
  end

  before do
    allow(CurrentContext).to receive(:source).and_return("graphql")
  end

  it "creates a new customer" do
    expect(result).to be_success

    customer = result.customer
    expect(customer.id).to be_present
    expect(customer.organization_id).to eq(organization.id)
    expect(customer.billing_entity_id).to eq(billing_entity.id)
    expect(customer.external_id).to eq(create_args[:external_id])
    expect(customer.name).to eq(create_args[:name])
    expect(customer.currency).to eq("EUR")
    expect(customer.timezone).to be_nil
    expect(customer.invoice_grace_period).to be_nil
    expect(customer.subscription_invoice_issuing_date_anchor).to eq("current_period_end")
    expect(customer.subscription_invoice_issuing_date_adjustment).to eq("keep_anchor")
    expect(customer).to be_customer_account
    expect(customer).not_to be_exclude_from_dunning_campaign

    shipping_address = create_args[:shipping_address]
    expect(customer.shipping_address_line1).to eq(shipping_address[:address_line1])
    expect(customer.shipping_address_line2).to eq(shipping_address[:address_line2])
    expect(customer.shipping_city).to eq(shipping_address[:city])
    expect(customer.shipping_zipcode).to eq(shipping_address[:zipcode])
    expect(customer.shipping_state).to eq(shipping_address[:state])
    expect(customer.shipping_country).to eq(shipping_address[:country])
  end

  context "when net_payment_term is provided" do
    before { create_args[:net_payment_term] = 30 }

    it "writes the structured payment term alias" do
      expect(result.customer.reload).to have_attributes(
        net_payment_term: 30,
        payment_term: {"term_type" => "net", "days" => 30}
      )
    end
  end

  context "when net_payment_term is not provided" do
    it "leaves both the alias and the structured payment term unset" do
      expect(result.customer.reload).to have_attributes(net_payment_term: nil, payment_term: nil)
    end
  end

  context "when payment_term is provided" do
    before { create_args[:payment_term] = {term_type: "end_of_month"} }

    it "writes the structured term with a null alias" do
      expect(result.customer.reload).to have_attributes(
        net_payment_term: nil,
        payment_term: {"term_type" => "end_of_month"}
      )
    end
  end

  context "when payment_term has an invalid shape" do
    before { create_args[:payment_term] = {term_type: "net", days: -1} }

    it "returns a validation failure" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages[:payment_term]).to eq(["invalid_days"])
    end
  end

  it "calls SendWebhookJob with customer.created" do
    result

    expect(SendWebhookJob).to have_been_enqueued.with("customer.created", result.customer)
  end

  context "when the caller holds a transaction" do
    it "sends customer.created only once the caller commits" do
      ActiveRecord::Base.transaction do
        result

        expect(SendWebhookJob).not_to have_been_enqueued.with("customer.created", anything)
      end

      expect(SendWebhookJob).to have_been_enqueued.with("customer.created", result.customer)
    end

    it "sends no customer.created when the caller rolls back" do
      ActiveRecord::Base.transaction do
        result
        raise ActiveRecord::Rollback
      end

      expect(SendWebhookJob).not_to have_been_enqueued.with("customer.created", anything)
    end
  end

  it "produces an activity log" do
    result

    expect(Utils::ActivityLog).to have_produced("customer.created").after_commit.with(result.customer)
  end

  context "when the provider lookup has an unexpected failure" do
    let(:create_args) { super().merge(payment_provider: "stripe") }
    let(:lookup_result) do
      PaymentProviders::FindService::Result.new.service_failure!(code: "unexpected_provider_error", message: "Lookup failed")
    end

    before do
      allow(CurrentContext).to receive(:source).and_return("api")
      allow(PaymentProviders::FindService).to receive(:call).and_return(lookup_result)
    end

    it "preserves the service failure without creating a customer" do
      expect { result }.not_to change(Customer, :count)
      expect(result.error).to eq(lookup_result.error)
    end
  end

  context "with a database uniqueness conflict" do
    let(:customer) { build(:customer, organization:, billing_entity:) }
    let(:constraint) { "index_customers_on_external_id_and_organization_id" }
    let(:database_result) { instance_double(PG::Result, error_field: constraint) }
    let(:database_error) { PG::UniqueViolation.new("duplicate value") }
    let(:write_error) { ActiveRecord::RecordNotUnique.new("duplicate value") }

    before do
      allow(database_error).to receive(:result).and_return(database_result)
      allow(customer).to receive(:save!) { raise write_error, cause: database_error }
      allow(Customer).to receive(:new).and_return(customer)
    end

    it "returns a validation error for an external ID collision" do
      expect { result }.not_to change(Customer, :count)
      expect(result.error.messages).to eq(external_id: ["value_already_exist"])
      expect(SendWebhookJob).not_to have_been_enqueued.with("customer.created", anything)
    end

    context "with another constraint" do
      let(:constraint) { "customers_pkey" }

      it "does not hide the database error" do
        expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
      end
    end
  end

  context "with invoice custom section codes" do
    let(:section) { create(:invoice_custom_section, organization:) }
    let(:create_args) { super().merge(invoice_custom_section_codes: [section.code]) }

    it "assigns the organization's sections" do
      expect(result).to be_success
      expect(result.customer.manual_selected_invoice_custom_sections).to eq([section])
    end

    context "with conflicting section settings" do
      let(:create_args) { super().merge(skip_invoice_custom_sections: true) }

      it "rolls back customer creation" do
        expect { result }.not_to change(Customer, :count)
        expect(result).to be_failure
        expect(SendWebhookJob).not_to have_been_enqueued.with("customer.created", anything)
      end
    end
  end

  context "when organization has multiple billing entities" do
    let(:billing_entity_2) { create(:billing_entity, organization:) }

    before { billing_entity_2 }

    it "creates a customer assigned to the organization's default billing entity" do
      expect(result).to be_success
      expect(result.customer.billing_entity).to be_present
      expect(result.customer.billing_entity).to eq(organization.default_billing_entity)
    end

    context "with billing_entity_code" do
      before do
        create_args.merge!(billing_entity_code: billing_entity_2.code)
      end

      it "creates a new customer" do
        expect(result).to be_success
        expect(result.customer.billing_entity).to eq(billing_entity_2)
      end
    end
  end

  context "when organization has no active billing entity" do
    before do
      organization.billing_entities.update_all(archived_at: Time.current) # rubocop:disable Rails/SkipsModelValidations
    end

    it "return a failed result" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("billing_entity")
    end
  end

  context "when billing_entity_code belongs to an archived billing entity" do
    let(:billing_entity_2) { create(:billing_entity, organization:) }

    before do
      billing_entity_2.update!(archived_at: Time.current)
      create_args.merge!(billing_entity_code: billing_entity_2.code)
    end

    it "return a failed result" do
      expect(result).to be_failure
      expect(result.error).to be_a(BaseService::NotFoundFailure)
      expect(result.error.resource).to eq("billing_entity")
    end
  end

  context "with premium features", :premium do
    let(:create_args) do
      {
        external_id: SecureRandom.uuid,
        name: "Foo Bar",
        firstname: "First",
        lastname: "Last",
        organization_id: organization.id,
        timezone: "Europe/Paris",
        invoice_grace_period: 2
      }
    end

    it "creates a new customer" do
      expect(result).to be_success

      customer = result.customer
      expect(customer.firstname).to eq(create_args[:firstname])
      expect(customer.lastname).to eq(create_args[:lastname])
      expect(customer.customer_type).to be_nil
      expect(customer.timezone).to eq("Europe/Paris")
      expect(customer.invoice_grace_period).to eq(2)
    end

    context "with revenue share feature enabled and account_type 'partner'" do
      let(:organization) do
        create(:organization, premium_integrations: ["revenue_share"])
      end

      before do
        create_args.merge!(account_type: "partner")
      end

      it "creates a customer as partner_account" do
        expect(result).to be_success
        expect(result.customer).to be_partner_account
        expect(result.customer).to be_exclude_from_dunning_campaign
      end
    end
  end

  context "with customer_type" do
    let(:create_args) do
      {
        external_id: SecureRandom.uuid,
        name: "Foo Bar",
        customer_type: "individual",
        organization_id: organization.id
      }
    end

    it "creates customer with customer_type" do
      expect(result).to be_success
      expect(result.customer.customer_type).to eq(create_args[:customer_type])
    end
  end

  context "with an x402 agent address" do
    let(:create_args) { {organization_id: organization.id, external_id:, x402_agent_address: "0xf4a43b9cc729c9e4e139cb86808f48e3ed09dcb2"} }

    it "stores the checksummed address" do
      expect(result.customer.x402_agent_address).to eq("0xf4a43B9cc729c9E4E139CB86808f48e3eD09Dcb2")
    end
  end

  context "with a malformed x402 agent address" do
    let(:create_args) { {organization_id: organization.id, external_id:, x402_agent_address: "0x1234"} }

    it "returns a validation failure" do
      expect(result.error.messages).to eq(x402_agent_address: ["invalid_format"])
    end
  end

  context "with exclude_from_dunning_campaign" do
    let(:create_args) { {organization_id: organization.id, external_id:, exclude_from_dunning_campaign: true} }

    it "excludes the customer from dunning campaigns" do
      expect(result.customer).to be_exclude_from_dunning_campaign
    end

    context "with revenue share enabled", :premium do
      let(:organization) { create(:organization, premium_integrations: ["revenue_share"]) }

      it "keeps the exclusion" do
        expect(result.customer).to be_exclude_from_dunning_campaign
      end
    end
  end

  context "with metadata" do
    let(:create_args) do
      {
        external_id: SecureRandom.uuid,
        name: "Foo Bar",
        organization_id: organization.id,
        currency: "EUR",
        metadata: [
          {
            key: "manager name",
            value: "John",
            display_in_invoice: true
          },
          {
            key: "manager address",
            value: "Test",
            display_in_invoice: false
          }
        ]
      }
    end

    it "creates customer with metadata" do
      expect(result).to be_success
      expect(result.customer.metadata.count).to eq(2)
    end
  end

  context "when customer already exists" do
    let(:customer) do
      create(:customer, organization:, external_id: create_args[:external_id])
    end

    before { customer }

    it "return a failed result" do
      expect(result).to be_failure
    end
  end

  context "with validation error" do
    let(:create_args) do
      {
        name: "Foo Bar"
      }
    end

    it "return a failed result" do
      expect(result).to be_failure
    end
  end

  context "with a provider customer id but no payment provider" do
    let(:create_args) do
      {
        external_id: SecureRandom.uuid,
        name: "Foo Bar",
        organization_id: organization.id,
        provider_customer: {provider_customer_id: "cus_12345"}
      }
    end

    it "creates the customer without a provider customer" do
      expect(result).to be_success
      expect(result.customer).to have_attributes(payment_provider: nil, provider_customer: nil)
    end
  end

  context "with stripe payment provider" do
    before do
      create(
        :stripe_provider,
        organization:
      )
    end

    context "with provider customer id" do
      let(:create_args) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          organization_id: organization.id,
          payment_provider: "stripe",
          provider_customer: {provider_customer_id: "cus_12345"}
        }
      end

      it "creates a payment provider customer" do
        expect(result).to be_success
        expect(result.customer.id).to be_present
        expect(result.customer.payment_provider).to eq("stripe")
        expect(result.customer.stripe_customer).to be_present
        expect(result.customer.stripe_customer.provider_customer_id).to eq("cus_12345")
      end
    end
  end

  context "with gocardless payment provider" do
    before do
      create(
        :gocardless_provider,
        organization:
      )
    end

    context "with provider customer id" do
      let(:create_args) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          organization_id: organization.id,
          payment_provider: "gocardless",
          provider_customer: {provider_customer_id: "cus_12345"}
        }
      end

      it "creates a payment provider customer" do
        expect(result).to be_success
        expect(result.customer.id).to be_present
        expect(result.customer.payment_provider).to eq("gocardless")
        expect(result.customer.gocardless_customer).to be_present
        expect(result.customer.gocardless_customer.provider_customer_id).to eq("cus_12345")
      end
    end

    context "with sync option enabled" do
      let(:create_args) do
        {
          external_id: SecureRandom.uuid,
          name: "Foo Bar",
          organization_id: organization.id,
          payment_provider: "gocardless",
          provider_customer: {sync_with_provider: true}
        }
      end

      it "creates a payment provider customer" do
        expect(result).to be_success
        expect(result.customer.id).to be_present
        expect(result.customer.payment_provider).to eq("gocardless")
        expect(result.customer.gocardless_customer).to be_present
      end
    end
  end

  context "with multi_connection" do
    let(:create_args) do
      {
        external_id: SecureRandom.uuid,
        name: "Foo Bar",
        organization_id: organization.id,
        payment_provider: "stripe",
        payment_provider_code: "stripe_eu",
        provider_customer: {provider_customer_id: "cus_12345", provider_payment_methods: %w[sepa_debit]}
      }
    end
    let(:stripe_provider) { create(:stripe_provider, organization:, code: "stripe_eu") }

    before do
      organization.update!(feature_flags: ["multi_connection"])
      stripe_provider
      create(:stripe_provider, organization:, code: "stripe_us")
    end

    it "creates the default connection to the provider matching the code" do
      expect(result).to be_success
      expect(result.customer).to have_attributes(payment_provider: "stripe", payment_provider_code: "stripe_eu")

      connection = result.customer.payment_provider_customers.sole
      expect(result.customer.provider_customer).to eq(connection)
      expect(connection).to have_attributes(
        payment_provider_id: stripe_provider.id,
        code: "stripe_eu",
        provider_customer_id: "cus_12345",
        provider_payment_methods: %w[sepa_debit],
        is_default: true
      )
    end

    context "without a payment provider" do
      let(:create_args) { super().except(:payment_provider, :payment_provider_code, :provider_customer) }

      it "creates the customer without connection" do
        expect(result).to be_success
        expect(result.customer).to have_attributes(payment_provider: nil, payment_provider_code: nil, provider_customer: nil)
        expect(result.customer.payment_provider_customers).to be_empty
      end
    end

    context "when the connection is invalid" do
      let(:create_args) { super().merge(provider_customer: {provider_customer_id: "cus_12345", provider_payment_methods: %w[foo]}) }

      it "returns the failure of the connection" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages.keys).to eq([:provider_payment_methods])
        expect(SendWebhookJob).not_to have_been_enqueued.with("customer.created", anything)
      end
    end
  end

  context "with account_type 'partner'" do
    before do
      create_args.merge!(account_type: "partner")
    end

    it "creates a customer as customer_account" do
      expect(result).to be_success
      expect(result.customer).to be_customer_account
      expect(result.customer).not_to be_exclude_from_dunning_campaign
    end
  end

  context "when organization has eu tax management" do
    let(:tax_code) { "lago_eu_fr_standard" }
    let(:eu_tax_result) { Customers::EuAutoTaxesService::Result.new }

    before do
      create(:tax, organization:, code: "lago_eu_fr_standard", rate: 20.0)
      organization.update(eu_tax_management: true)

      eu_tax_result.tax_code = tax_code
      eu_tax_result.tax_codes = [tax_code]
      allow(Customers::EuAutoTaxesService).to receive(:call).and_return(eu_tax_result)
    end

    it "assigns the right tax to the customer" do
      expect(result).to be_success

      tax = result.customer.taxes.first
      expect(tax.code).to eq("lago_eu_fr_standard")
    end

    context "when eu tax code is not applicable" do
      let(:eu_tax_result) { Customers::EuAutoTaxesService::Result.new.not_allowed_failure!(code: "") }

      it "does not apply tax" do
        expect(result).to be_success
        expect(result.customer.taxes).to eq([])
      end
    end
  end

  context "when a non EU customer without tax identification number is created" do
    let(:billing_entity) { create(:billing_entity, country: "FR", eu_tax_management: true) }
    let(:create_args) do
      {organization_id: organization.id, external_id:, name: "Foo Bar", currency: "EUR", country: "GB", tax_codes:}
    end
    let(:tax_codes) { ["uk_vat"] }

    before do
      create(:tax, organization:, code: "lago_eu_tax_exempt", rate: 0.0)
      create(:tax, organization:, code: "uk_vat", rate: 20.0)
    end

    it "applies the custom tax only" do
      expect(result).to be_success
      expect(result.customer.taxes.pluck(:code)).to eq(["uk_vat"])
    end

    context "without tax codes" do
      let(:tax_codes) { nil }

      it "applies the EU exemption" do
        expect(result).to be_success
        expect(result.customer.taxes.pluck(:code)).to eq(["lago_eu_tax_exempt"])
      end
    end
  end
end
