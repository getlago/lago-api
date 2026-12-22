# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequests::Payments::GeneratePaymentUrlService do
  subject(:generate_payment_url_service) { described_class.new(payable: payment_request) }

  let_it_be(:organization) { create_default(:organization) }
  let(:customer) { create(:customer, organization:, payment_provider: provider, payment_provider_code: code) }
  let(:payment_request) { create(:payment_request, customer:) }
  let(:provider) { "stripe" }
  let(:code) { "stripe_1" }
  let(:payment_provider) { create(:stripe_provider, code:, organization:) }
  let(:provider_customer) { create(:stripe_customer, payment_provider:, customer:) }

  describe ".call" do
    before do
      provider_customer

      allow(::Stripe::Checkout::Session).to receive(:create)
        .and_return({"url" => "https://example55.com"})
    end

    it "returns the generated payment url" do
      result = generate_payment_url_service.call

      expect(result.payment_url).to eq("https://example55.com")
    end

    context "when the stripe customer only uses a shared payment token" do
      let(:provider_customer) { create(:stripe_customer, payment_provider:, customer:, provider_payment_methods: %w[shared_payment_token]) }

      it "refuses before calling Stripe" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error.messages[:base]).to eq(["payment_url_not_available_for_shared_payment_token"])
        expect(::Stripe::Checkout::Session).not_to have_received(:create)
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

    context "when payment provider is gocardless" do
      let(:provider) { "gocardless" }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["invalid_payment_provider"])
      end
    end

    context "when the invoices snapshotted a payment connection other than the customer's provider" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:provider) { "gocardless" }
      let(:invoice) { create(:invoice, customer:, organization:) }
      let(:payment_request) { create(:payment_request, customer:, invoices: [invoice]) }

      before { create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: provider_customer) }

      it "generates the payment url through the snapshotted connection" do
        result = generate_payment_url_service.call

        expect(result.payment_url).to eq("https://example55.com")
        expect(::Stripe::Checkout::Session).to have_received(:create)
          .with(hash_including(customer: provider_customer.provider_customer_id), hash_including(api_key: payment_provider.secret_key))
      end
    end

    context "when the invoices skipped the payment connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
      let(:invoice) { create(:invoice, customer:, organization:) }
      let(:payment_request) { create(:payment_request, customer:, invoices: [invoice]) }

      before { create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: nil) }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error.messages[:base]).to eq(["no_linked_payment_provider"])
      end

      context "when multi_connection is disabled" do
        let(:organization) { create(:organization) }

        it "generates the payment url through the customer's provider" do
          result = generate_payment_url_service.call

          expect(result.payment_url).to eq("https://example55.com")
          expect(::Stripe::Checkout::Session).to have_received(:create)
            .with(hash_including(customer: provider_customer.provider_customer_id), hash_including(api_key: payment_provider.secret_key))
        end
      end
    end

    context "when payment request's payment status is invalid" do
      before { payment_request.payment_succeeded! }

      it "returns an error" do
        result = generate_payment_url_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:base]).to eq(["invalid_payment_status"])
        expect(result.payment_url).to be_nil
      end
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

  context "when the customer has no payment provider code and the organization has several providers of its type" do
    let(:code) { nil }
    let(:payment_provider) { nil }
    let(:provider_customer) { nil }

    before do
      create(:stripe_provider, code: "stripe_1", organization:)
      create(:stripe_provider, code: "stripe_2", organization:)
    end

    it "returns its own result without a payment url" do
      result = generate_payment_url_service.call

      expect(result).to be_a(described_class::Result)
      expect(result).not_to be_success
      expect(result.payment_url).to be_nil
      expect(result.error).to be_a(BaseService::ServiceFailure)
      expect(result.error.code).to eq("payment_provider_code_missing")
    end
  end

  context "when provider service return a third party error" do
    let(:provider) { "cashfree" }
    let(:code) { "cashfree_1" }

    let(:payment_provider) { create(:cashfree_provider, code:, organization:) }
    let(:provider_customer) { create(:cashfree_customer, payment_provider:, customer:) }

    let(:error_result) do
      PaymentRequests::Payments::CashfreeService::RESULTS.fetch(:generate_payment_url).new.tap do |result|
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
      provider_customer

      allow(PaymentRequests::Payments::CashfreeService)
        .to receive(:call)
        .with(:generate_payment_url, payment_request)
        .and_return(error_result)
    end

    it "delivers an error webhook" do
      expect { generate_payment_url_service.call }
        .to enqueue_job(SendWebhookJob)
        .with(
          "payment_request.payment_failure",
          payment_request,
          provider_customer_id: provider_customer.provider_customer_id,
          provider_error: {
            message: '{"code: "link_post_failed", "type": "invalid_request_error"}',
            error_code: "400"
          }
        ).on_queue(webhook_queue)
    end

    it "returns a third party error" do
      result = generate_payment_url_service.call

      expect(result).to be_a(described_class::Result)
      expect(result).not_to be_success
      expect(result.payment_url).to be_nil
      expect(result.error).to be_a(BaseService::ThirdPartyFailure)
      expect(result.error.third_party).to eq(error_result.error.third_party)
      expect(result.error.error_code).to eq(error_result.error.error_code)
      expect(result.error.error_message).to eq(error_result.error.error_message)
    end
  end

  context "when provider service return an error" do
    let(:error_result) do
      PaymentRequests::Payments::StripeService::RESULTS.fetch(:generate_payment_url).new.tap do |result|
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
      provider_customer

      allow(PaymentRequests::Payments::StripeService)
        .to receive(:call)
        .with(:generate_payment_url, payment_request)
        .and_return(error_result)
    end

    it "returns an error" do
      result = generate_payment_url_service.call

      expect(result).to be_a(described_class::Result)
      expect(result).not_to be_success
      expect(result.payment_url).to be_nil
      expect(result.error).to be_a(BaseService::ServiceFailure)
      expect(result.error.code).to eq(error_result.error.code)
      expect(result.error.error_message).to eq(error_result.error.error_message)
    end
  end
end
