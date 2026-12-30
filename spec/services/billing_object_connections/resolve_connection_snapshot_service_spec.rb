# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingObjectConnections::ResolveConnectionSnapshotService do
  subject(:result) { described_class.call(customer:, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }

  let_it_be(:stripe_connection) { create(:stripe_customer, customer:, code: "stripe_us", is_default: true) }
  let_it_be(:gocardless_connection) { create(:gocardless_customer, customer:, code: "gocardless_eu", is_default: false) }
  let_it_be(:netsuite_connection) { create(:netsuite_customer, customer:, code: "netsuite_main", is_default: true) }
  let_it_be(:xero_connection) { create(:xero_customer, customer:, code: "xero_main", is_default: false) }
  let_it_be(:hubspot_connection) { create(:hubspot_customer, customer:, code: "hubspot_main", is_default: true) }
  let_it_be(:anrok_connection) { create(:anrok_customer, customer:, code: "anrok_main", is_default: true) }

  let(:defaults) do
    {
      "payment" => stripe_connection,
      "tax" => anrok_connection,
      "accounting" => netsuite_connection,
      "crm" => hubspot_connection
    }
  end

  describe "#call" do
    context "without params" do
      subject(:result) { described_class.call(customer:) }

      it "returns the customer default of every category" do
        expect(result).to be_success
        expect(result.connection_snapshot).to eq(defaults)
      end
    end

    context "when the connections key is absent" do
      let(:params) { {name: "whatever"} }

      it "returns the customer default of every category" do
        expect(result.connection_snapshot).to eq(defaults)
      end
    end

    context "with a payment code" do
      let(:params) { {connections: {payment: {code: "gocardless_eu"}}} }

      it "uses the connection of that code and the defaults elsewhere" do
        expect(result).to be_success
        expect(result.connection_snapshot).to eq(defaults.merge("payment" => gocardless_connection))
      end
    end

    context "with an integration code" do
      let(:params) { {connections: {accounting: {code: "xero_main"}}} }

      it "uses the connection of that code" do
        expect(result.connection_snapshot).to eq(defaults.merge("accounting" => xero_connection))
      end
    end

    context "with skip" do
      let(:params) { {connections: {crm: {behavior: "skip"}}} }

      it "leaves that category out, even though the customer has a default" do
        expect(result.connection_snapshot).to eq(defaults.except("crm"))
      end
    end

    context "with inherit" do
      let(:params) { {connections: {payment: {behavior: "inherit"}}} }

      it "uses the customer default" do
        expect(result.connection_snapshot).to eq(defaults)
      end
    end

    context "with every category at once" do
      let(:params) do
        {
          connections: {
            payment: {code: "gocardless_eu"},
            tax: {behavior: "inherit"},
            accounting: {code: "xero_main"},
            crm: {behavior: "skip"}
          }
        }
      end

      it "applies each choice" do
        expect(result.connection_snapshot).to eq(
          "payment" => gocardless_connection,
          "tax" => anrok_connection,
          "accounting" => xero_connection
        )
      end
    end

    context "with tax skipped" do
      let(:params) { {connections: {tax: {behavior: "skip"}}} }

      it "leaves the tax category out" do
        expect(result.connection_snapshot).to eq(defaults.except("tax"))
      end
    end

    context "with a code that matches no connection of the customer" do
      let(:params) { {connections: {payment: {code: "unknown"}}} }

      it "returns a validation failure" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq(connections: ["connection_not_found"])
      end
    end

    context "with a code that belongs to another category" do
      let(:params) { {connections: {tax: {code: "netsuite_main"}}} }

      it "returns a validation failure" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq(connections: ["connection_not_found"])
      end
    end

    context "when the customer has several connections and no default" do
      subject(:result) { described_class.call(customer: other_customer, params:) }

      let(:other_customer) { create(:customer, organization:) }
      let(:params) { {} }

      before do
        create(:stripe_customer, customer: other_customer, code: "stripe_us", is_default: false)
        create(:gocardless_customer, customer: other_customer, code: "gocardless_eu", is_default: false)
      end

      it "leaves the payment category out" do
        expect(result).to be_success
        expect(result.connection_snapshot).to eq({})
      end
    end

    context "when the customer has connections in some categories only" do
      subject(:result) { described_class.call(customer: other_customer, params:) }

      let(:other_customer) { create(:customer, organization:) }
      let(:params) { {} }
      let(:other_stripe_connection) do
        create(:stripe_customer, customer: other_customer, code: "stripe_us", is_default: true)
      end
      let(:other_anrok_connection) do
        create(:anrok_customer, customer: other_customer, code: "anrok_main", is_default: true)
      end

      before do
        other_stripe_connection
        other_anrok_connection
      end

      it "includes only the categories that have a connection" do
        expect(result).to be_success
        expect(result.connection_snapshot).to eq(
          "payment" => other_stripe_connection,
          "tax" => other_anrok_connection
        )
      end
    end

    context "when the customer has a single payment connection that is not flagged as default" do
      subject(:result) { described_class.call(customer: other_customer, params:) }

      let(:other_customer) { create(:customer, organization:) }
      let(:params) { {} }

      before { create(:stripe_customer, customer: other_customer, code: "stripe_us", is_default: false) }

      it "leaves the payment category out" do
        expect(result).to be_success
        expect(result.connection_snapshot).to eq({})
      end
    end

    context "when the customer has no connection" do
      subject(:result) { described_class.call(customer: other_customer, params:) }

      let(:other_customer) { create(:customer, organization:) }
      let(:params) { {connections: {payment: {behavior: "inherit"}}} }

      it "returns an empty snapshot" do
        expect(result).to be_success
        expect(result.connection_snapshot).to eq({})
      end
    end
  end
end
