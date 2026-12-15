# frozen_string_literal: true

require "rails_helper"

RSpec.describe IntegrationCustomers::BaseCustomer do
  subject(:integration_customer) { described_class.new(integration:, customer:, type:, external_customer_id:, organization:) }

  let(:integration) { create(:netsuite_integration) }
  let(:type) { "IntegrationCustomers::NetsuiteCustomer" }
  let(:customer) { create(:customer) }
  let(:organization) { customer.organization }
  let(:external_customer_id) { "123" }

  it { is_expected.to belong_to(:integration).class_name("Integrations::BaseIntegration") }
  it { is_expected.to belong_to(:customer) }
  it { is_expected.to belong_to(:organization) }
  it { is_expected.to have_many(:billing_object_connections).with_foreign_key(:integration_customer_id).dependent(:destroy) }

  it { expect(described_class.table_name).to eq("integration_customers") }

  describe "enums" do
    it do
      expect(subject).to define_enum_for(:category)
        .backed_by_column_of_type(:enum)
        .validating(allowing_nil: true)
        .with_values(payment: "payment", tax: "tax", accounting: "accounting", crm: "crm")
    end
  end

  describe "derivation callbacks" do
    it "derives the category from the STI type" do
      integration_customer.category = nil
      integration_customer.valid?

      expect(integration_customer.category).to eq("accounting")
    end

    it "derives the accounting category of a QuickBooks link" do
      quickbooks_customer = build(:quickbooks_customer, category: nil)
      quickbooks_customer.valid?

      expect(quickbooks_customer.category).to eq("accounting")
    end

    it "derives the code from the integration when absent" do
      integration.update!(code: "ns_eu")
      integration_customer.code = nil
      integration_customer.valid?

      expect(integration_customer.code).to eq("ns_eu")
    end

    it "keeps an explicit code" do
      integration_customer.code = "custom_code"
      integration_customer.valid?

      expect(integration_customer.code).to eq("custom_code")
    end
  end

  describe ".category_for" do
    it "returns the connection category of the given customer type" do
      expect(described_class.category_for("IntegrationCustomers::AnrokCustomer")).to eq("tax")
      expect(described_class.category_for("IntegrationCustomers::AvalaraCustomer")).to eq("tax")
      expect(described_class.category_for("IntegrationCustomers::FonoaCustomer")).to eq("tax")
      expect(described_class.category_for("IntegrationCustomers::NetsuiteCustomer")).to eq("accounting")
      expect(described_class.category_for("IntegrationCustomers::XeroCustomer")).to eq("accounting")
      expect(described_class.category_for("IntegrationCustomers::QuickbooksCustomer")).to eq("accounting")
      expect(described_class.category_for("IntegrationCustomers::HubspotCustomer")).to eq("crm")
      expect(described_class.category_for("IntegrationCustomers::SalesforceCustomer")).to eq("crm")
      expect(described_class.category_for("IntegrationCustomers::OktaCustomer")).to be_nil
    end
  end

  describe ".accounting_kind" do
    let(:netsuite_customer) { create(:netsuite_customer) }
    let(:xero_customer) { create(:xero_customer) }
    let(:quickbooks_customer) { create(:quickbooks_customer) }
    let(:anrok_customer) { create(:anrok_customer) }
    let(:avalara_customer) { create(:avalara_customer) }
    let(:hubspot_customer) { create(:hubspot_customer) }
    let(:salesforce_customer) { create(:salesforce_customer) }

    before do
      netsuite_customer
      xero_customer
      quickbooks_customer
      anrok_customer
      avalara_customer
      hubspot_customer
      salesforce_customer
    end

    it "returns only accounting kind customers" do
      expect(described_class.accounting_kind).to contain_exactly(netsuite_customer, xero_customer, quickbooks_customer)
    end

    it "filters on the accounting types of CATEGORY_BY_TYPE" do
      accounting_types = described_class::CATEGORY_BY_TYPE.select { |_, category| category == "accounting" }.keys

      expect(described_class.accounting_kind.where_values_hash["type"]).to match_array(accounting_types)
    end

    context "when CATEGORY_BY_TYPE maps another type to accounting" do
      before do
        stub_const(
          "#{described_class}::CATEGORY_BY_TYPE",
          described_class::CATEGORY_BY_TYPE.merge("IntegrationCustomers::HubspotCustomer" => "accounting")
        )
      end

      it "includes links of that type" do
        expect(described_class.accounting_kind).to contain_exactly(
          netsuite_customer, xero_customer, quickbooks_customer, hubspot_customer
        )
      end
    end
  end

  describe ".tax_kind" do
    let(:netsuite_customer) { create(:netsuite_customer) }
    let(:xero_customer) { create(:xero_customer) }
    let(:anrok_customer) { create(:anrok_customer) }
    let(:avalara_customer) { create(:avalara_customer) }
    let(:fonoa_customer) { create(:fonoa_customer) }

    before do
      netsuite_customer
      xero_customer
      anrok_customer
      avalara_customer
      fonoa_customer
    end

    it "returns only tax kind customers" do
      expect(described_class.tax_kind).to contain_exactly(anrok_customer, avalara_customer, fonoa_customer)
    end
  end

  describe ".hubspot_kind and .salesforce_kind" do
    let(:netsuite_customer) { create(:netsuite_customer) }
    let(:xero_customer) { create(:xero_customer) }
    let(:anrok_customer) { create(:anrok_customer) }
    let(:hubspot_customer) { create(:hubspot_customer) }
    let(:salesforce_customer) { create(:salesforce_customer) }

    before do
      netsuite_customer
      xero_customer
      anrok_customer
      hubspot_customer
      salesforce_customer
    end

    it "returns only hubspot kind customers" do
      expect(described_class.hubspot_kind).to contain_exactly(hubspot_customer)
    end

    it "returns only salesforce kind customers" do
      expect(described_class.salesforce_kind).to contain_exactly(salesforce_customer)
    end
  end

  describe ".customer_type" do
    subject(:customer_type_call) { described_class.customer_type(type) }

    context "when type is netsuite" do
      let(:type) { "netsuite" }
      let(:customer_type) { "IntegrationCustomers::NetsuiteCustomer" }

      it "returns customer type" do
        expect(subject).to eq(customer_type)
      end
    end

    context "when type is okta" do
      let(:type) { "okta" }
      let(:customer_type) { "IntegrationCustomers::OktaCustomer" }

      it "returns customer type" do
        expect(subject).to eq(customer_type)
      end
    end

    context "when type is anrok" do
      let(:type) { "anrok" }
      let(:customer_type) { "IntegrationCustomers::AnrokCustomer" }

      it "returns customer type" do
        expect(subject).to eq(customer_type)
      end
    end

    context "when type is xero" do
      let(:type) { "xero" }
      let(:customer_type) { "IntegrationCustomers::XeroCustomer" }

      it "returns customer type" do
        expect(subject).to eq(customer_type)
      end
    end

    context "when type is quickbooks" do
      let(:type) { "quickbooks" }
      let(:customer_type) { "IntegrationCustomers::QuickbooksCustomer" }

      it "returns customer type" do
        expect(subject).to eq(customer_type)
      end
    end

    context "when type is hubspot" do
      let(:type) { "hubspot" }
      let(:customer_type) { "IntegrationCustomers::HubspotCustomer" }

      it "returns customer type" do
        expect(subject).to eq(customer_type)
      end
    end

    context "when type is salesforce" do
      let(:type) { "salesforce" }
      let(:customer_type) { "IntegrationCustomers::SalesforceCustomer" }

      it "returns customer type" do
        expect(subject).to eq(customer_type)
      end
    end

    context "when type is not supported" do
      let(:type) { "n/a" }

      it "raises an error" do
        expect { subject }.to raise_error(NotImplementedError)
      end
    end
  end

  describe "#push_to_settings" do
    it "push the value into settings" do
      integration_customer.push_to_settings(key: "key1", value: "val1")

      expect(integration_customer.settings).to eq(
        {
          "key1" => "val1"
        }
      )
    end
  end

  describe "#get_from_settings" do
    before { integration_customer.push_to_settings(key: "key1", value: "val1") }

    it { expect(integration_customer.get_from_settings("key1")).to eq("val1") }

    it { expect(integration_customer.get_from_settings(nil)).to be_nil }
    it { expect(integration_customer.get_from_settings("foo")).to be_nil }
  end

  describe "#public_settings" do
    before { integration_customer.push_to_settings(key: "key1", value: "val1") }

    it { expect(integration_customer.public_settings).to eq("key1" => "val1") }
  end

  describe "#sync_with_provider" do
    it "assigns and retrieve a setting" do
      integration_customer.sync_with_provider = true
      expect(integration_customer.sync_with_provider).to eq(true)
    end
  end

  describe "#tax_kind?" do
    context "with tax integration" do
      let(:integration) { create(:anrok_integration) }
      let(:type) { "IntegrationCustomers::AnrokCustomer" }

      it "returns true" do
        expect(integration_customer).to be_tax_kind
      end
    end

    context "with fonoa integration" do
      let(:integration) { create(:fonoa_integration) }
      let(:type) { "IntegrationCustomers::FonoaCustomer" }

      it "returns true" do
        expect(integration_customer).to be_tax_kind
      end
    end

    context "without tax integration" do
      it "returns false" do
        expect(integration_customer).not_to be_tax_kind
      end
    end
  end

  describe "validations" do
    describe "of code uniqueness" do
      subject { create(:netsuite_customer, code: "netsuite_main", category: "accounting") }

      it { is_expected.to validate_uniqueness_of(:code).scoped_to(:customer_id, :category).allow_nil }
    end

    describe "of customer id uniqueness" do
      let(:errors) { another_integration_customer.errors }

      context "when it is unique in scope of type" do
        subject(:another_integration_customer) do
          described_class.new(integration: another_integration, customer:, type:, external_customer_id:)
        end

        let(:another_integration) { create(:netsuite_integration) }

        before { another_integration_customer.valid? }

        it "does not add an error" do
          expect(errors.where(:customer_id, :taken)).not_to be_present
        end
      end

      context "when it is not unique in scope of type" do
        subject(:another_integration_customer) do
          described_class.new(integration:, customer:, type:, external_customer_id:, organization: organization)
        end

        before do
          described_class.create(integration:, customer:, type:, external_customer_id:, organization: organization)
          another_integration_customer.valid?
        end

        it "adds an error" do
          expect(errors.where(:customer_id, :taken)).to be_present
        end
      end
    end

    describe "tax integration uniqueness validation" do
      context "when no tax integration exists for a customer" do
        let(:integration) { create(:anrok_integration) }
        let(:type) { "IntegrationCustomers::AnrokCustomer" }

        it "allows creating a first tax integration" do
          expect(integration_customer).to be_valid
        end
      end

      context "when a tax integration already exists for the customer" do
        let(:integration) { create(:anrok_integration) }
        let(:type) { "IntegrationCustomers::AnrokCustomer" }

        context "with existing anrok integration" do
          before do
            create(:anrok_customer, customer:)
          end

          it "is invalid for a second AnrokCustomer" do
            expect(integration_customer).not_to be_valid
            expect(integration_customer.errors[:type]).to include("tax_integration_exists")
          end
        end

        context "with existing avalara integration" do
          before do
            create(:avalara_customer, customer:)
          end

          it "is invalid for a different tax integration" do
            expect(integration_customer).not_to be_valid
            expect(integration_customer.errors[:type]).to include("tax_integration_exists")
          end
        end

        context "with existing fonoa integration" do
          before { create(:fonoa_customer, customer:) }

          it "is invalid for an Anrok link" do
            expect(integration_customer).not_to be_valid
            expect(integration_customer.errors[:type]).to include("tax_integration_exists")
          end
        end

        context "with a fonoa link requested" do
          let(:integration) { create(:fonoa_integration, organization:) }
          let(:type) { "IntegrationCustomers::FonoaCustomer" }

          context "with existing anrok integration" do
            before { create(:anrok_customer, customer:) }

            it "is invalid" do
              expect(integration_customer).not_to be_valid
              expect(integration_customer.errors[:type]).to include("tax_integration_exists")
            end
          end

          context "with existing avalara integration" do
            before { create(:avalara_customer, customer:) }

            it "is invalid" do
              expect(integration_customer).not_to be_valid
              expect(integration_customer.errors[:type]).to include("tax_integration_exists")
            end
          end
        end

        context "when validating persisted record" do
          before do
            integration_customer.save!
          end

          it "does not add any errors" do
            expect(integration_customer).to be_valid
          end
        end
      end
    end
  end
end
