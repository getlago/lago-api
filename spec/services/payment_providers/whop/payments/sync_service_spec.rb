# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Payments::SyncService do
  subject(:result) { described_class.call(payment_provider: whop_provider, whop_payment_id: "pay_Lago1234567890", event_type:) }

  let_it_be(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, payment_provider: "whop", payment_provider_code: whop_provider.code) }
  let(:whop_provider) { create(:whop_provider, organization:) }
  let(:whop_customer) { create(:whop_customer, customer:, payment_provider: whop_provider) }
  let(:invoice) do
    create(:invoice, organization:, customer:, total_amount_cents: 10_000, currency: "USD", status: :finalized, payment_status: :pending,
      ready_for_payment_processing: false)
  end
  let(:payment) do
    create(:payment, payable: invoice, payment_provider: whop_provider, payment_provider_customer: whop_customer,
      amount_cents: 10_000, amount_currency: "USD", provider_payment_id: nil, status: "pending", payable_payment_status: "processing")
  end
  let(:event_type) { "payment.succeeded" }
  let(:metadata) do
    {"lago_payment_id" => payment.id, "lago_payable_id" => invoice.id, "lago_payable_type" => "Invoice", "lago_payment_provider_id" => whop_provider.id}
  end
  let(:whop_payment) { JSON.parse(File.read("spec/fixtures/whop/payment.json")).merge("metadata" => metadata) }
  let(:payment_url) { "https://api.whop.com/api/v1/payments/pay_Lago1234567890" }

  before do
    stub_request(:get, payment_url).to_return(status: 200, body: whop_payment.to_json)
    stub_request(:post, "#{payment_url}/void").to_return(status: 200, body: whop_payment.merge("status" => "void").to_json)
  end

  context "when Whop collected an automatic charge" do
    it "marks the payment and the invoice as succeeded, once" do
      expect(result).to be_success
      expect(payment.reload).to have_attributes(provider_payment_id: "pay_Lago1234567890", status: "paid", payable_payment_status: "succeeded")
      expect(invoice.reload).to have_attributes(payment_status: "succeeded", total_paid_amount_cents: 10_000)
      expect(SendWebhookJob).to have_been_enqueued.with("payment.succeeded", payment).once

      described_class.call(payment_provider: whop_provider, whop_payment_id: "pay_Lago1234567890", event_type:)
      expect(SendWebhookJob).to have_been_enqueued.with("payment.succeeded", payment).once
    end
  end

  context "when Whop is still collecting" do
    let(:event_type) { "payment.pending" }
    let(:whop_payment) { super().merge("status" => "pending", "substatus" => "pending") }

    it "leaves the invoice pending and out of dunning" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("processing")
      expect(invoice.reload).to have_attributes(payment_status: "pending", ready_for_payment_processing: false)
    end
  end

  context "when a bank debit Whop was collecting settles days later" do
    before { payment.update!(provider_payment_id: "pay_Lago1234567890") }

    it "marks the payment and the invoice as succeeded" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("succeeded")
      expect(invoice.reload).to have_attributes(payment_status: "succeeded", total_paid_amount_cents: 10_000)
    end
  end

  context "when the bank refuses a debit Whop was collecting" do
    let(:event_type) { "payment.failed" }
    let(:whop_payment) { super().merge("status" => "open", "substatus" => "failed", "voidable" => true) }

    before { payment.update!(provider_payment_id: "pay_Lago1234567890") }

    it "fails the payment and opens the invoice to dunning" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("failed")
      expect(invoice.reload).to have_attributes(payment_status: "failed", ready_for_payment_processing: true)
    end
  end

  context "when Whop declined the charge" do
    let(:event_type) { "payment.failed" }
    let(:whop_payment) { super().merge("status" => "open", "substatus" => "failed", "voidable" => true) }

    it "voids it on Whop, fails the payment and the invoice, and tells the merchant" do
      expect(result).to be_success
      expect(WebMock).to have_requested(:post, "#{payment_url}/void")
      expect(payment.reload).to have_attributes(status: "failed", payable_payment_status: "failed")
      expect(invoice.reload).to have_attributes(payment_status: "failed", ready_for_payment_processing: true)
      expect(SendWebhookJob).to have_been_enqueued.with("invoice.payment_status_updated", invoice)
    end
  end

  context "when the refresh finds a charge waiting for 3D Secure" do
    let(:event_type) { nil }
    let(:whop_payment) { super().merge("status" => "open", "substatus" => "pending") }

    before do
      stub_request(:get, "#{payment_url}/status").to_return(status: 200, body: {status: "requires_action"}.to_json)
    end

    it "fails the payment" do
      expect(result).to be_success
      expect(payment.reload).to have_attributes(status: "requires_action", payable_payment_status: "failed")
    end
  end

  context "when the refresh finds a charge still processing" do
    let(:event_type) { nil }
    let(:whop_payment) { super().merge("status" => "pending", "substatus" => "pending") }

    before do
      stub_request(:get, "#{payment_url}/status").to_return(status: 200, body: {status: "processing"}.to_json)
    end

    it "leaves it processing" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("processing")
    end
  end

  context "when the bank asks the buyer for 3D Secure on an off-session charge" do
    let(:event_type) { "payment.requires_action" }
    let(:whop_payment) { super().merge("status" => "open", "substatus" => "pending") }

    it "fails the payment" do
      expect(result).to be_success
      expect(payment.reload).to have_attributes(status: "requires_action", payable_payment_status: "failed")
    end
  end

  context "when a pending report arrives after the payment failed, as Whop redelivers events for days" do
    let(:event_type) { "payment.pending" }
    let(:whop_payment) { super().merge("status" => "open", "substatus" => "pending") }

    before do
      payment.update!(provider_payment_id: "pay_Lago1234567890", status: "failed", payable_payment_status: "failed")
      invoice.update!(payment_status: :failed, ready_for_payment_processing: true)
    end

    it "keeps the payment and the invoice failed, so dunning can charge again" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("failed")
      expect(invoice.reload).to have_attributes(payment_status: "failed", ready_for_payment_processing: true)
    end
  end

  context "when a failure arrives after the payment was collected" do
    let(:event_type) { "payment.failed" }

    it "keeps the payment succeeded" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("succeeded")
    end
  end

  context "when the payment pays a payment request" do
    let(:payment_request) do
      create(:payment_request, organization:, customer:, amount_cents: 10_000, amount_currency: "USD", invoices: [invoice])
    end
    let(:payment) do
      create(:payment, payable: payment_request, payment_provider: whop_provider, payment_provider_customer: whop_customer,
        amount_cents: 10_000, amount_currency: "USD", provider_payment_id: nil, status: "pending", payable_payment_status: "processing")
    end
    let(:metadata) do
      {"lago_payment_id" => payment.id, "lago_payable_id" => payment_request.id, "lago_payable_type" => "PaymentRequest",
       "lago_payment_provider_id" => whop_provider.id}
    end

    it "marks the payment request and its invoices as succeeded" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("succeeded")
      expect(payment_request.reload.payment_status).to eq("succeeded")
      expect(invoice.reload.payment_status).to eq("succeeded")
    end
  end

  context "when the buyer paid a checkout link" do
    let(:invoice) do
      create(:invoice, organization:, customer:, total_amount_cents: 10_000, currency: "EUR", status: :finalized, payment_status: :pending,
        ready_for_payment_processing: false)
    end
    let(:metadata) { {"lago_payable_id" => invoice.id, "lago_payable_type" => "Invoice", "lago_payment_provider_id" => whop_provider.id} }

    before { whop_customer }

    context "when the account settles in another currency" do
      let(:whop_payment) do
        super().merge("currency" => "usd", "total" => {"amount" => "108.00", "currency" => "usd"},
          "presentment_total" => {"amount" => "100.00", "currency" => "eur"})
      end

      it "records what the buyer paid, in the currency they paid in" do
        expect(result.payment).to have_attributes(amount_cents: 10_000, amount_currency: "EUR", payable_payment_status: "succeeded")
        expect(invoice.reload.payment_status).to eq("succeeded")
      end
    end

    context "when Whop added tax on top of the price" do
      let(:whop_payment) do
        super().merge("tax_behavior" => "exclusive", "presentment_total" => {"amount" => "120.00", "currency" => "eur"},
          "presentment_tax_amount" => {"amount" => "20.00", "currency" => "eur"})
      end

      it "counts only the price towards the invoice" do
        expect(result.payment).to have_attributes(amount_cents: 10_000, amount_currency: "EUR")
        expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.payment_failure", any_args)
      end
    end
  end

  context "when another Lago connection to the same Whop account started it" do
    let(:metadata) { super().merge("lago_payment_provider_id" => SecureRandom.uuid) }

    it "ignores it" do
      expect(result).to be_success
      expect(payment.reload.payable_payment_status).to eq("processing")
    end
  end

  context "when the Lago payment is bound to another Whop payment" do
    before { payment.update!(provider_payment_id: "pay_Other1234567890") }

    it "ignores the report" do
      expect(result).to be_success
      expect(payment.reload).to have_attributes(provider_payment_id: "pay_Other1234567890", payable_payment_status: "processing")
    end
  end
end
