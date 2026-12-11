# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Whop::Payments::CreateService do
  subject(:result) { described_class.call(payment:, reference:, metadata:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:whop_provider) { create(:whop_provider, organization:, account_id: "biz_Lago1234567890") }
  let(:whop_customer) do
    create(:whop_customer, customer:, payment_provider: whop_provider, provider_customer_id: "mber_Lago1234567890")
  end
  let(:payment_method) do
    create(:payment_method, customer:, payment_provider_customer: whop_customer, provider_method_id: "payt_Lago1234567890")
  end
  let(:currency) { "USD" }
  let(:amount_cents) { 12_345 }
  let(:invoice) { create(:invoice, organization:, customer:, total_amount_cents: amount_cents, currency:) }
  let(:payment) do
    create(:payment, payable: invoice, payment_provider: whop_provider, payment_provider_customer: whop_customer,
      payment_method:, amount_cents:, amount_currency: currency, provider_payment_id: nil, status: "pending", payable_payment_status: "pending")
  end
  let(:reference) { "Acme - Invoice ACME-001" }
  let(:metadata) { {lago_invoice_id: invoice.id, lago_customer_id: customer.id} }
  let(:whop_response) { JSON.parse(File.read("spec/fixtures/whop/payment.json")).merge("status" => "open", "substatus" => "pending") }
  let(:payments_url) { "https://api.whop.com/api/v1/payments" }

  before do
    stub_request(:post, payments_url).to_return(status: 201, body: whop_response.to_json)
  end

  it "charges the saved payment method off session" do
    expect(result).to be_success
    expect(payment.reload).to have_attributes(
      provider_payment_id: "pay_Lago1234567890",
      status: "open",
      payable_payment_status: "processing"
    )

    expect(WebMock).to have_requested(:post, payments_url).with(
      headers: {"Idempotency-Key" => "payment-#{payment.id}"},
      body: {
        account_id: "biz_Lago1234567890",
        member_id: "mber_Lago1234567890",
        payment_method_id: "payt_Lago1234567890",
        off_session: true,
        variant: {currency: "usd", billing_type: "one_time", initial_price: 123.45, override_tax_type: "inclusive", title: "Lago payment"},
        metadata: {
          lago_invoice_id: invoice.id,
          lago_customer_id: customer.id,
          lago_reference: reference,
          lago_payment_id: payment.id,
          lago_payable_id: invoice.id,
          lago_payable_type: "Invoice",
          lago_organization_id: organization.id,
          lago_payment_provider_id: whop_provider.id
        }
      }
    )
  end

  context "with a zero-decimal currency" do
    let(:currency) { "JPY" }
    let(:amount_cents) { 1500 }

    it "sends the amount in yen" do
      result

      expect(WebMock).to have_requested(:post, payments_url).with(body: hash_including("variant" => hash_including("initial_price" => 1500.0)))
    end
  end

  context "with a three-decimal currency" do
    let(:currency) { "KWD" }
    let(:amount_cents) { 1234 }

    it "sends the amount in dinars" do
      result

      expect(WebMock).to have_requested(:post, payments_url).with(body: hash_including("variant" => hash_including("initial_price" => 1.234)))
    end
  end

  context "when Whop collects it right away" do
    let(:whop_response) { JSON.parse(File.read("spec/fixtures/whop/payment.json")) }

    it "marks the payment as succeeded" do
      expect(result.payment.payable_payment_status).to eq("succeeded")
    end
  end

  context "when Whop declines it right away" do
    let(:whop_response) { JSON.parse(File.read("spec/fixtures/whop/payment.json")).merge("status" => "open", "substatus" => "failed", "voidable" => true) }

    before { stub_request(:post, "#{payments_url}/pay_Lago1234567890/void").to_return(status: 200, body: "{}") }

    it "voids it on Whop so it cannot be collected later, and fails it" do
      expect(result.payment.payable_payment_status).to eq("failed")
      expect(WebMock).to have_requested(:post, "#{payments_url}/pay_Lago1234567890/void")
    end
  end

  context "when the payment webhook was recorded before Whop answered" do
    before do
      allow(payment).to receive(:with_lock).and_wrap_original do |original, &block|
        Payment.where(id: payment.id).update_all(status: "paid", payable_payment_status: "succeeded", provider_payment_id: "pay_Lago1234567890") # rubocop:disable Rails/SkipsModelValidations
        original.call(&block)
      end
    end

    it "keeps the payment succeeded, and hands the invoice that outcome rather than the stale response" do
      expect(result).to be_success
      expect(result.payment.payable_payment_status).to eq("succeeded")
      expect(payment.reload).to have_attributes(status: "paid", payable_payment_status: "succeeded")
    end
  end

  context "when Whop refuses the charge" do
    before do
      stub_request(:post, payments_url)
        .to_return(status: 422, body: {error: {type: "invalid_request", message: "Payment method not found"}}.to_json)
    end

    it "fails the payment" do
      expect(result).not_to be_success
      expect(result.error.code).to eq("whop_error")
      expect(result.error_code).to eq("422")
      expect(result.reraise).to be(false)
      expect(payment.reload).to have_attributes(status: "failed", payable_payment_status: "failed")
    end
  end

  context "when Whop refuses the key" do
    before { stub_request(:post, payments_url).to_return(status: 403, body: "{}") }

    it "fails the payment and reraises, as the merchant has to fix the connection" do
      expect(result.reraise).to be(true)
    end
  end

  context "when Whop is still processing the same idempotent request" do
    before { stub_request(:post, payments_url).to_return(status: 409, body: "{}") }

    it "raises a connection error so the job retries" do
      expect { result }.to raise_error(Invoices::Payments::ConnectionError)
    end
  end

  context "when Whop rate limits the request" do
    before { stub_request(:post, payments_url).to_return(status: 429, body: "{}") }

    it "raises a rate limit error so the job retries" do
      expect { result }.to raise_error(Invoices::Payments::RateLimitError)
    end
  end

  context "when Whop is unavailable" do
    before { stub_request(:post, payments_url).to_return(status: 503, body: "{}") }

    it "raises a connection error so the job retries" do
      expect { result }.to raise_error(Invoices::Payments::ConnectionError)
    end
  end
end
