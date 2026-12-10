# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::SnapshotConnectionsService do
  subject(:result) { described_class.call(invoice:, connections:) }

  let_it_be(:organization, refind: true) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:payment_connection) { create(:stripe_customer, customer:, organization:) }
  let_it_be(:tax_connection) { create(:anrok_customer, customer:, organization:) }
  let_it_be(:accounting_connection) { create(:netsuite_customer, customer:, organization:) }
  let_it_be(:crm_connection) { create(:hubspot_customer, customer:, organization:) }

  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:connections) do
    {
      "payment" => payment_connection,
      "tax" => tax_connection,
      "accounting" => accounting_connection,
      "crm" => crm_connection
    }
  end

  let(:payment_row) do
    have_attributes(category: "payment", organization_id: organization.id, payment_provider_customer_id: payment_connection.id, integration_customer_id: nil)
  end
  let(:tax_row) do
    have_attributes(category: "tax", organization_id: organization.id, payment_provider_customer_id: nil, integration_customer_id: tax_connection.id)
  end
  let(:accounting_row) do
    have_attributes(category: "accounting", organization_id: organization.id, payment_provider_customer_id: nil, integration_customer_id: accounting_connection.id)
  end
  let(:crm_row) do
    have_attributes(category: "crm", organization_id: organization.id, payment_provider_customer_id: nil, integration_customer_id: crm_connection.id)
  end

  before { organization.enable_feature_flag!(:multi_connection) }

  it "snapshots the connection of every category" do
    expect(result).to be_success
    expect(result.invoice).to eq(invoice)
    expect(invoice.invoice_connections.reload).to match_array([payment_row, tax_row, accounting_row, crm_row])
  end

  context "with symbol keys" do
    let(:connections) { {payment: payment_connection, tax: tax_connection} }

    it "snapshots the connections" do
      expect(result).to be_success
      expect(invoice.invoice_connections.reload).to match_array([payment_row, tax_row])
    end
  end

  context "when payment has no connection" do
    let(:connections) do
      {
        "payment" => nil,
        "tax" => tax_connection,
        "accounting" => accounting_connection,
        "crm" => crm_connection
      }
    end

    it "creates no payment row" do
      expect(result).to be_success
      expect(invoice.invoice_connections.reload).to match_array([tax_row, accounting_row, crm_row])
    end
  end

  context "when some categories are missing" do
    let(:connections) { {"payment" => payment_connection} }

    it "creates no row for the missing categories" do
      expect(result).to be_success
      expect(invoice.invoice_connections.reload).to match_array([payment_row])
    end
  end

  context "when every connection is nil" do
    let(:connections) { {"payment" => nil, "tax" => nil} }

    it "creates no connection" do
      expect(result).to be_success
      expect(invoice.invoice_connections.count).to eq(0)
    end
  end

  context "when some categories are missing" do
    let(:connections) { {"payment" => payment_connection} }

    it "snapshots the missing categories as skipped" do
      expect(result).to be_success
      expect_valid_snapshot(
        tax_connection_id: nil,
        accounting_connection_id: nil,
        crm_connection_id: nil
      )
    end
  end

  context "when the connections are empty" do
    let(:connections) { {} }

    it "snapshots every category as skipped" do
      expect(result).to be_success
      expect_valid_snapshot(
        payment_connection_id: nil,
        tax_connection_id: nil,
        accounting_connection_id: nil,
        crm_connection_id: nil
      )
    end
  end

  context "when the invoice already has a snapshot" do
    before { described_class.call!(invoice:, connections:) }

    it "raises on the unique index" do
      expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  context "when the connections is nil" do
    let(:connections) { nil }

    it "creates no connection" do
      expect(result).to be_success
      expect(invoice.invoice_connections.count).to eq(0)
    end
  end

  context "when the connections are invalid" do
    shared_examples "an invalid snapshot" do
      it "fails without creating any connection" do
        expect(result).to be_failure
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(connections: ["value_is_invalid"])
        expect(invoice.invoice_connections.count).to eq(0)
      end
    end

    context "with an unknown category" do
      let(:connections) { {"payment" => payment_connection, "taxes" => tax_connection} }

      it_behaves_like "an invalid snapshot"
    end

    context "with an integration customer as the payment connection" do
      let(:connections) { {"payment" => tax_connection} }

      it_behaves_like "an invalid snapshot"
    end

    context "with a payment provider customer as an integration connection" do
      let(:connections) { {"tax" => payment_connection} }

      it_behaves_like "an invalid snapshot"
    end

    context "with an integration customer of another category" do
      let(:connections) { {"crm" => tax_connection} }

      it_behaves_like "an invalid snapshot"
    end

    context "with a connection of another customer" do
      let(:other_customer) { create(:customer, organization:) }
      let(:connections) { {"payment" => create(:stripe_customer, customer: other_customer, organization:)} }

      it_behaves_like "an invalid snapshot"
    end
  end

  context "when the invoice already has a snapshot" do
    before { described_class.call!(invoice:, connections:) }

    it "raises on the unique index" do
      expect { result }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end

  context "when the multi_connection flag is disabled" do
    before { organization.disable_feature_flag!(:multi_connection) }

    it "creates no connection" do
      expect(result).to be_success
      expect(invoice.invoice_connections.count).to eq(0)
    end
  end
end
