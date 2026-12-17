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

    context "with whole amounts" do
      it "sends an integer in USD" do
        payment.update!(amount_cents: 200)

        expect(body["TotalAmt"]).to eq(2).and be_an(Integer)
      end

      it "sends the amount as is in JPY, which has no subunit" do
        payment.update!(amount_cents: 1_500, amount_currency: "JPY")

        expect(body["TotalAmt"]).to eq(1_500).and be_an(Integer)
      end
    end

    context "when the payment is made late in the UTC day for a customer ahead of UTC" do
      let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo") }

      before { payment.update!(created_at: Time.zone.parse("2026-12-02T23:00:00Z")) }

      it "dates it in the customer's timezone" do
        expect(body["TxnDate"]).to eq("2026-12-03")
      end
    end

    context "with a manual payment entered as a date only, for a customer behind UTC" do
      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }

      before { payment.update!(payment_type: :manual, reference: "check-1", created_at: Time.zone.parse("2026-12-03")) }

      it "keeps the date entered" do
        expect(body["TxnDate"]).to eq("2026-12-03")
      end
    end

    context "with a fallback item and no account mapping" do
      before do
        create(:quickbooks_collection_mapping, integration:, mapping_type: :fallback_item, settings: {external_id: "77"})
      end

      it "leaves the deposit account to QuickBooks" do
        expect(body).not_to have_key("DepositToAccountRef")
      end
    end

    context "with an account mapping" do
      before do
        create(:quickbooks_collection_mapping, integration:, mapping_type: :account, settings: {external_id: "35"})
      end

      it "deposits the payment to that account" do
        expect(body["DepositToAccountRef"]).to eq("value" => "35")
      end
    end

    context "with a payment on a payment request" do
      let(:other_invoice) { create(:invoice, customer:, organization:, total_amount_cents: 3_000) }
      let(:invoice) { create(:invoice, customer:, organization:, total_amount_cents: 7_000) }
      let(:payment_request) { create(:payment_request, customer:, organization:, amount_cents: 7_500, amount_currency: "USD") }
      let(:payment) { create(:payment, payable: payment_request, amount_cents: 7_500, amount_currency: "USD") }
      let(:other_integration_invoice) { create(:integration_resource, syncable: other_invoice, integration:) }

      before do
        create(:payment_request_applied_invoice, payment_request:, invoice:)
        create(:payment_request_applied_invoice, payment_request:, invoice: other_invoice)
        create(:payment, payable: invoice, amount_cents: 2_000, amount_currency: "USD", payable_payment_status: :succeeded)
        create(:payment, payable: invoice, amount_cents: 1_000, amount_currency: "USD", payable_payment_status: :failed)
        create(:credit_note, invoice:, customer:, status: :finalized, offset_amount_cents: 500)
        other_integration_invoice
      end

      it "pays each invoice its total less its credit note offsets and succeeded direct payments" do
        # 7_000 total - 500 credit note offset - 2_000 succeeded direct payment = 4_500 (the failed 1_000 payment
        # is ignored), and 3_000 for the other invoice: 7_500 in all.
        expect(body["TotalAmt"]).to eq(75)
        expect(body["Line"]).to contain_exactly(
          {"Amount" => 45, "LinkedTxn" => [{"TxnId" => integration_invoice.external_id, "TxnType" => "Invoice"}]},
          {"Amount" => 30, "LinkedTxn" => [{"TxnId" => other_integration_invoice.external_id, "TxnType" => "Invoice"}]}
        )
      end

      context "when an invoice of the request is not synced" do
        let(:other_integration_invoice) { nil }

        it "waits for it" do
          expect { body }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |e| expect(e.code).to eq("invoice_missing") }
        end
      end

      context "when the payment is above what the invoices still owe" do
        let(:payment) { create(:payment, payable: payment_request, amount_cents: 9_000, amount_currency: "USD") }

        it "pays each invoice its share and leaves the rest unapplied" do
          expect(body["TotalAmt"]).to eq(90)
          expect(body["Line"].sum { |line| line["Amount"] }).to eq(75)
        end
      end

      context "when an invoice was paid by hand while the request was pending" do
        let(:payment) { create(:payment, payable: payment_request, amount_cents: 7_500, amount_currency: "USD") }

        before do
          create(:payment, payable: other_invoice, amount_cents: 3_000, amount_currency: "USD", payable_payment_status: :succeeded)
        end

        it "gives it no line and leaves its part unapplied" do
          expect(body["TotalAmt"]).to eq(75)
          expect(body["Line"]).to eq(
            [{"Amount" => 45, "LinkedTxn" => [{"TxnId" => integration_invoice.external_id, "TxnType" => "Invoice"}]}]
          )
        end
      end

      context "when direct payments exceed an invoice total" do
        before do
          create(:payment, payable: other_invoice, amount_cents: 3_500, amount_currency: "USD", payable_payment_status: :succeeded)
        end

        it "gives it no line rather than a negative one" do
          expect(body["Line"].map { |line| line["Amount"] }).to eq([45])
        end
      end

      context "when the payment is below what the invoices still owe" do
        let(:payment) { create(:payment, payable: payment_request, amount_cents: 6_000, amount_currency: "USD") }

        it "refuses the split" do
          expect { body }.to raise_error(Integrations::Aggregator::BasePayload::Failure) { |e| expect(e.code).to eq("payment_split_mismatch") }
        end
      end
    end
  end
end
