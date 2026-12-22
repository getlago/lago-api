# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Payments::GeneratePaymentUrlService do
  subject(:generate_payment_url_service) { described_class.new(invoice:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, payment_provider: provider, payment_provider_code: code) }
  let(:invoice) { create(:invoice, customer:) }
  let(:provider) { "stripe" }
  let(:code) { "stripe_1" }
  let(:payment_provider) { create(:stripe_provider, code:, organization:) }
  let!(:provider_customer) { create(:stripe_customer, payment_provider:, customer:) }

  describe ".call" do
    context "when payment provider is linked" do
      before do
        provider_customer

        allow(::Stripe::Checkout::Session).to receive(:create)
          .and_return({"url" => "https://example55.com"})
      end

      it "returns the generated payment url" do
        result = generate_payment_url_service.call

        expect(result.payment_url).to eq("https://example55.com")
      end

      context "when invoice is open" do
        let(:invoice) { create(:invoice, customer:, status: :open) }

        it "returns the generated payment url" do
          result = generate_payment_url_service.call

          expect(result.payment_url).to eq("https://example55.com")
        end
      end
    end

    context "when the stripe customer only uses a shared payment token" do
      let!(:provider_customer) { create(:stripe_customer, payment_provider:, customer:, provider_payment_methods: %w[shared_payment_token]) }

      before { allow(::Stripe::Checkout::Session).to receive(:create) }

      it "refuses before creating a payment intent or calling Stripe" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error.messages[:base]).to eq(["payment_url_not_available_for_shared_payment_token"])
        expect(PaymentIntent.where(invoice:)).to be_empty
        expect(::Stripe::Checkout::Session).not_to have_received(:create)
      end
    end

    context "when invoice is blank" do
      it "returns an error" do
        result = described_class.call(invoice: nil)

        expect(result).not_to be_success
        expect(result.error.message).to eq("invoice_not_found")
      end
    end

    context "when payment provider is blank" do
      let(:provider) { nil }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["no_linked_payment_provider"])
      end
    end

    context "when payment provider is missing" do
      let(:payment_provider) { nil }
      let(:provider_customer) { nil }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["missing_payment_provider"])
      end
    end

    context "when payment provider customer is missing" do
      let(:provider_customer) { nil }

      before { payment_provider }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["missing_payment_provider_customer"])
      end
    end

    context "when payment provider is gocardless" do
      let(:provider) { "gocardless" }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["invalid_payment_provider"])
      end
    end

    context "when the invoice snapshotted a payment connection other than the customer's provider" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:invoice) { create(:invoice, customer:, organization:) }
      let(:provider) { "gocardless" }

      before do
        create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: provider_customer)

        allow(::Stripe::Checkout::Session).to receive(:create)
          .and_return({"url" => "https://example55.com"})
      end

      it "generates the payment url through the snapshotted connection" do
        result = generate_payment_url_service.call

        expect(result.payment_url).to eq("https://example55.com")
        expect(::Stripe::Checkout::Session).to have_received(:create)
          .with(hash_including(customer: provider_customer.provider_customer_id), hash_including(api_key: payment_provider.secret_key))
      end
    end

    context "when the invoice skipped the payment connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:invoice) { create(:invoice, customer:, organization:) }

      before { create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: nil) }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error.messages[:base]).to eq(["no_linked_payment_provider"])
      end

      context "when multi_connection is disabled" do
        let(:organization) { create(:organization) }

        before do
          allow(::Stripe::Checkout::Session).to receive(:create)
            .and_return({"url" => "https://example55.com"})
        end

        it "generates the payment url through the customer's provider" do
          result = generate_payment_url_service.call

          expect(result.payment_url).to eq("https://example55.com")
          expect(::Stripe::Checkout::Session).to have_received(:create)
            .with(hash_including(customer: provider_customer.provider_customer_id), hash_including(api_key: payment_provider.secret_key))
        end
      end
    end

    context "when invoice payment status is invalid" do
      before { invoice.payment_succeeded! }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["invalid_invoice_status_or_payment_status"])
      end
    end

    context "when invoice is still generating" do
      let(:invoice) { create(:invoice, customer:, status: :generating) }

      before do
        allow(::Stripe::Checkout::Session).to receive(:create)
          .and_return({"url" => "https://example55.com"})
      end

      it "refuses before creating a payment intent or calling Stripe" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["invalid_invoice_status_or_payment_status"])
        expect(PaymentIntent.where(invoice:)).to be_empty
        expect(::Stripe::Checkout::Session).not_to have_received(:create)
      end
    end

    context "when invoice is pending on the tax provider" do
      let(:invoice) { create(:invoice, customer:, status: :pending, tax_status: :pending, total_amount_cents: 0) }

      before do
        allow(::Stripe::Checkout::Session).to receive(:create)
          .and_return({"url" => "https://example55.com"})
      end

      it "refuses before creating a payment intent or calling Stripe" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["invalid_invoice_status_or_payment_status"])
        expect(PaymentIntent.where(invoice:)).to be_empty
        expect(::Stripe::Checkout::Session).not_to have_received(:create)
      end
    end

    %i[draft voided failed closed].each do |status|
      context "when invoice is #{status}" do
        let(:invoice) { create(:invoice, customer:, status:) }

        before do
          allow(::Stripe::Checkout::Session).to receive(:create)
            .and_return({"url" => "https://example55.com"})
        end

        it "refuses before creating a payment intent or calling Stripe" do
          result = generate_payment_url_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:base]).to eq(["invalid_invoice_status_or_payment_status"])
          expect(PaymentIntent.where(invoice:)).to be_empty
          expect(::Stripe::Checkout::Session).not_to have_received(:create)
        end
      end
    end

    context "when provider service return a third party error" do
      let(:provider) { "cashfree" }
      let(:code) { "cashfree_1" }

      let(:payment_provider) { create(:cashfree_provider, code:, organization:) }
      let!(:provider_customer) { create(:cashfree_customer, payment_provider:, customer:) }

      let(:error_result) do
        described_class::Result.new.tap do |result|
          result.fail_with_error!(
            BaseService::ThirdPartyFailure.new(
              result,
              third_party: "Cashfree",
              error_code: "400",
              error_message: '{"code: "link_post_failed", "type": "invalid_request_error"}'
            )
          )
        end
      end

      before do
        allow(Invoices::Payments::CashfreeService)
          .to receive(:call)
          .and_return(error_result)
      end

      it "delivers an error webhook" do
        expect { generate_payment_url_service.call }
          .to enqueue_job(SendWebhookJob)
          .with(
            "invoice.payment_failure",
            invoice,
            provider_customer_id: provider_customer.provider_customer_id,
            provider_error: {
              message: '{"code: "link_post_failed", "type": "invalid_request_error"}',
              error_code: "400"
            }
          ).on_queue(webhook_queue)
      end

      it "returns a third party error" do
        result = generate_payment_url_service.call

        expect(result).to eq(error_result)
      end
    end

    context "when provider service return an error" do
      let(:error_result) do
        described_class::Result.new.tap do |result|
          result.fail_with_error!(
            BaseService::ServiceFailure.new(
              result,
              code: "400",
              error_message: "error"
            )
          )
        end
      end

      before do
        allow(Invoices::Payments::StripeService)
          .to receive(:call)
          .and_return(error_result)
      end

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).to eq(error_result)
      end
    end
  end
end
