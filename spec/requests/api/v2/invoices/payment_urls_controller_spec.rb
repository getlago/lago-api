# frozen_string_literal: true

require "rails_helper"

RSpec.describe Api::V2::Invoices::PaymentUrlsController do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"]) }
  let(:legacy_invoice) { create(:invoice, organization:, customer:) }

  describe "POST /api/v2/invoices/:id/payment_url" do
    subject { post_with_token(organization, "/api/v2/invoices/#{invoice_id}/payment_url") }

    let(:customer) { create(:customer, organization:, payment_provider: "stripe", payment_provider_code: stripe_provider.code) }
    let(:stripe_provider) { create(:stripe_provider, organization:, code: "stripe_1") }
    let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, status:) }
    let(:invoice_id) { invoice.id }
    let(:status) { :finalized }

    before do
      create(:stripe_customer, customer:, payment_provider: stripe_provider)
      allow(::Stripe::Checkout::Session).to receive(:create).and_return({"url" => "https://example.com"})
    end

    include_examples "requires API permission", "invoice", "write"

    it "returns the generated payment url" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:payment_url]).to eq(
        lago_customer_id: customer.id,
        external_customer_id: customer.external_id,
        payment_provider: "stripe",
        lago_invoice_id: invoice.id,
        payment_url: "https://example.com"
      )
    end

    context "with Adyen" do
      let(:customer) { create(:customer, organization:, payment_provider: "adyen", payment_provider_code: adyen_provider.code) }
      let(:adyen_provider) { create(:adyen_provider, organization:) }
      let(:adyen_customer) { create(:adyen_customer, customer:, payment_provider: adyen_provider) }
      let(:adyen_client) { instance_double(Adyen::Client) }
      let(:checkout) { Adyen::Checkout.new(adyen_client, 70) }
      let(:payment_links_api) { Adyen::PaymentLinksApi.new(adyen_client, 70) }
      let(:payment_links_response) { generate(:adyen_payment_links_response) }

      before do
        adyen_customer

        allow(Adyen::Client).to receive(:new).and_return(adyen_client)
        allow(adyen_client).to receive(:checkout).and_return(checkout)
        allow(checkout).to receive(:payment_links_api).and_return(payment_links_api)
        allow(payment_links_api).to receive(:payment_links).and_return(payment_links_response)
      end

      it "returns the generated payment url" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:payment_url]).to eq(
          lago_customer_id: customer.id,
          external_customer_id: customer.external_id,
          payment_provider: "adyen",
          lago_invoice_id: invoice.id,
          payment_url: "https://test.adyen.link/test"
        )
      end

      context "when Adyen refuses the payment link" do
        let(:payment_links_response) { generate(:adyen_payment_links_error_response) }

        it "returns a provider error naming the provider, with a single error webhook" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(
            code: "provider_error",
            details: [{code: "provider_error", field: "base", meta: {provider_name: "adyen", provider_error_code: "validation"}}]
          )
          expect(SendWebhookJob).to have_been_enqueued.once.with(
            "invoice.payment_failure",
            invoice,
            provider_customer_id: adyen_customer.provider_customer_id,
            provider_error: {message: "There are no payment methods available for the given parameters.", error_code: "validation"}
          )
        end
      end
    end

    context "when Stripe rate limits the request" do
      before do
        allow(::Stripe::Checkout::Session).to receive(:create).and_raise(::Stripe::RateLimitError.new("Too many requests"))
      end

      it "returns a too many provider requests error without a payment failure webhook" do
        subject

        expect(response).to have_http_status(:too_many_requests)
        expect(json).to eq(
          code: "too_many_provider_requests",
          details: [{code: "too_many_provider_requests", field: "base", meta: {provider_name: "stripe"}}]
        )
        expect(SendWebhookJob).not_to have_been_enqueued.with("invoice.payment_failure", any_args)
      end
    end

    context "when the invoice is a draft" do
      let(:status) { :draft }

      it "returns a validation error" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json).to eq(code: "validation_errors", details: [{code: "invalid_invoice_status_or_payment_status", field: "base", meta: {}}])
      end
    end

    context "when the invoice is a credit purchase waiting for its payment" do
      let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :credit_purchase, status: :open) }

      it "returns a not found error without creating a link" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(::Stripe::Checkout::Session).not_to have_received(:create)
      end
    end

    context "when the invoice is partly paid while its link is being created" do
      let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :contract, total_amount_cents: 1_000) }

      before do
        allow(::Stripe::Checkout::Session).to receive(:create) do
          Invoices::UpdateService.call!(invoice: Invoice.find(invoice.id), params: {total_paid_amount_cents: 400})
          {"url" => "https://example.com", "id" => "cs_late"}
        end
      end

      it "asks for a retry" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "concurrency_conflict", field: "base", meta: {}}])
      end
    end

    context "when the invoice is a legacy one" do
      let(:invoice_id) { legacy_invoice.id }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("invoice")
        expect(::Stripe::Checkout::Session).not_to have_received(:create)
      end
    end
  end
end
