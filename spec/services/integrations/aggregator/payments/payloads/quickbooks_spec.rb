# frozen_string_literal: true

require "rails_helper"

RSpec.describe Integrations::Aggregator::Payments::Payloads::Quickbooks do
  subject(:body) { described_class.new(integration:, payment:).body }

  let(:integration) { create(:quickbooks_integration) }
  let(:organization) { integration.organization }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, customer:, organization:) }
  let(:payment) { create(:payment, payable: invoice, amount_cents: 10_007, amount_currency: "USD") }
  let(:integration_customer) { create(:quickbooks_customer, customer:, integration:) }
  let(:integration_invoice) { create(:integration_resource, syncable: invoice, integration:) }

  before do
    integration_customer
    integration_invoice
  end

  describe "#body" do
    it "pays the synced invoice for the payment amount in currency units" do
      expect(body).to eq(
        "CustomerRef" => {"value" => integration_customer.external_customer_id},
        "TotalAmt" => 100.07,
        "TxnDate" => payment.created_at.utc.to_date.iso8601,
        "PrivateNote" => "Lago Payment: #{payment.id}",
        "Line" => [
          {
            "Amount" => 100.07,
            "LinkedTxn" => [{"TxnId" => integration_invoice.external_id, "TxnType" => "Invoice"}]
          }
        ]
      )
    end

    context "with an account mapping" do
      before do
        create(:quickbooks_collection_mapping, integration:, mapping_type: :account, settings: {external_id: "35"})
      end

      it "deposits the payment to that account" do
        expect(body["DepositToAccountRef"]).to eq("value" => "35")
      end
    end
  end
end
