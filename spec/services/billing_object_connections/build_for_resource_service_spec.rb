# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingObjectConnections::BuildForResourceService do
  subject(:result) { described_class.call(resource:, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:resource) { build(:subscription, customer:, organization:) }

  let_it_be(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us") }
  let_it_be(:netsuite_connection) { create(:netsuite_customer, customer:, code: "netsuite_main") }

  before_all do
    create(:gocardless_customer, customer:, code: "gocardless_us")
    create(:xero_customer, customer:, code: "xero_us", is_default: false)
  end

  describe "#call" do
    context "when the connections key is absent" do
      let(:params) { {name: "whatever"} }

      it "builds nothing" do
        expect(result).to be_success
        expect(resource.billing_object_connections).to be_empty
      end
    end

    context "when connections is empty" do
      let(:params) { {connections: {}} }

      it "builds nothing" do
        expect(result).to be_success
        expect(resource.billing_object_connections).to be_empty
      end
    end

    context "with a specific payment connection" do
      let(:params) { {connections: {payment: {code: "stripe_us"}}} }

      before { stripe_connection }

      it "builds an unsaved override pinning the payment provider customer" do
        expect { result }.not_to change(BillingObjectConnection, :count)

        expect(result.billing_object_connections).to match_array([
          have_attributes(
            owner: resource,
            category: "payment",
            behavior: "specific",
            organization_id: organization.id,
            payment_provider_customer: stripe_connection,
            integration_customer: nil
          )
        ])
      end
    end

    context "with a specific accounting connection" do
      let(:params) { {connections: {accounting: {code: "netsuite_main"}}} }

      before { netsuite_connection }

      it "builds an override pinning the integration customer" do
        expect { result }.not_to change(BillingObjectConnection, :count)

        expect(result.billing_object_connections).to match_array([
          have_attributes(
            category: "accounting",
            behavior: "specific",
            integration_customer: netsuite_connection,
            payment_provider_customer: nil
          )
        ])
      end
    end

    context "with skip" do
      let(:params) { {connections: {tax: {behavior: "skip"}}} }

      it "builds a skip override with no connection attached" do
        expect { result }.not_to change(BillingObjectConnection, :count)

        expect(result.billing_object_connections).to match_array([
          have_attributes(
            category: "tax",
            behavior: "skip",
            payment_provider_customer: nil,
            integration_customer: nil
          )
        ])
      end
    end

    context "with inherit" do
      let(:params) { {connections: {tax: {behavior: "inherit"}}} }

      it "builds nothing, since no override means inherit" do
        expect(result).to be_success
        expect(resource.billing_object_connections).to be_empty
      end
    end

    context "when the code does not resolve" do
      let(:params) { {connections: {payment: {code: "does_not_exist"}}} }

      it "fails with connection_not_found" do
        expect(result).not_to be_success
        expect(result.billing_object_connections).to be_nil
        expect(result.error.messages[:connections]).to include("connection_not_found")
      end
    end

    context "when the resource has no customer" do
      let(:resource) { build(:subscription, customer: nil, organization:) }
      let(:params) { {connections: {tax: {behavior: "skip"}}} }

      it "fails with customer not found" do
        expect(result).not_to be_success
        expect(resource.billing_object_connections).to be_empty
        expect(result.error.error_code).to eq("customer_not_found")
      end
    end

    context "when the behavior is unknown" do
      let(:params) { {connections: {tax: {behavior: "whatever"}}} }

      it "builds nothing" do
        expect(result).to be_success
        expect(resource.billing_object_connections).to be_empty
      end
    end

    context "when the code belongs to another customer" do
      let(:other_customer) { create(:customer, organization:) }
      let(:params) { {connections: {payment: {code: "stripe_other"}}} }

      before { create(:stripe_customer, customer: other_customer, code: "stripe_other") }

      it "fails with connection_not_found" do
        expect(result).not_to be_success
        expect(result.error.messages[:connections]).to include("connection_not_found")
      end
    end

    context "when the code exists in another category" do
      let(:params) { {connections: {crm: {code: "netsuite_main"}}} }

      before { netsuite_connection }

      it "fails with connection_not_found" do
        expect(result).not_to be_success
        expect(result.error.messages[:connections]).to include("connection_not_found")
      end
    end

    context "with every category at once" do
      let(:params) do
        {
          connections: {
            payment: {code: "stripe_us"},
            tax: {behavior: "skip"},
            accounting: {code: "netsuite_main"},
            crm: {behavior: "inherit"}
          }
        }
      end

      before do
        stripe_connection
        netsuite_connection
      end

      it "builds one override per category that is not inherited" do
        expect(result).to be_success
        expect(result.billing_object_connections).to match_array([
          have_attributes(category: "payment", payment_provider_customer: stripe_connection),
          have_attributes(category: "tax", behavior: "skip", payment_provider_customer: nil, integration_customer: nil),
          have_attributes(category: "accounting", integration_customer: netsuite_connection)
        ])
      end
    end

    context "when the resource is persisted" do
      let(:resource) { create(:wallet, customer:, organization:) }
      let(:params) { {connections: {payment: {code: "stripe_us"}}} }

      it "refuses to build" do
        expect { result }.to raise_error(ArgumentError, "resource must be unsaved")
        expect(resource.billing_object_connections).to be_empty
      end
    end
  end
end
