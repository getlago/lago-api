# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentRequests::Payments::MoneyhashService do
  let_it_be(:organization) { create_default(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:moneyhash_provider) { create(:moneyhash_provider, organization:) }
  let(:moneyhash_customer) { create(:moneyhash_customer, customer:, payment_provider: moneyhash_provider) }
  let(:payable) do
    create(
      :payment_request,
      organization:,
      customer:,
      amount_cents: 799,
      amount_currency: "USD",
      invoices: [invoice_1, invoice_2]
    )
  end

  let(:invoice_1) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents: 200,
      currency: "USD",
      ready_for_payment_processing: true
    )
  end

  let(:invoice_2) do
    create(
      :invoice,
      organization:,
      customer:,
      total_amount_cents: 599,
      currency: "USD",
      ready_for_payment_processing: true
    )
  end

  let(:payment_response_json) { JSON.parse(File.read(Rails.root.join("spec/fixtures/moneyhash/recurring_mit_payment_success_response.json"))) }
  let(:provider_payment_id) { payment_response_json.dig("data", "id") }

  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:response) { instance_double(Net::HTTPOK) }
  let(:endpoint) { "#{PaymentProviders::MoneyhashProvider.api_base_url}/api/v1.1/payments/intent/" }
  let(:default_payment_method) do
    create(:payment_method, customer:, payment_provider_customer: moneyhash_customer, provider_method_id: "test_payment_method")
  end

  describe ".call(:create)" do
    before do
      moneyhash_provider
      moneyhash_customer
      default_payment_method
      allow(LagoHttpClient::Client).to receive(:new).with(endpoint).and_return(lago_client)
    end

    {"FAILED" => true, "TIME_EXPIRED" => false}.each do |status, refused|
      context "when MoneyHash returns #{status} on creation" do
        let(:result) { described_class.call(:create, payable) }

        before do
          payment_response_json["data"]["status"] = status
          allow(lago_client).to receive(:post_with_response).and_return(response)
          allow(response).to receive(:body).and_return(payment_response_json.to_json)
        end

        it_behaves_like "a failed payment request with a credit purchase", refused:
      end
    end

    context "when moneyhash customer is missing provider customer id" do
      before { moneyhash_customer.update!(provider_customer_id: nil) }

      it "returns not found failure" do
        result = described_class.call(:create, payable)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("moneyhash_customer")
      end
    end

    context "when payment method is missing" do
      before { default_payment_method.update!(is_default: false) }

      it "returns not found failure" do
        result = described_class.call(:create, payable)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.resource).to eq("payment_method")
      end
    end

    context "with multi_connection and invoices snapshotted to the moneyhash connection" do
      let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

      before do
        [invoice_1, invoice_2].each do |invoice|
          create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: moneyhash_customer)
        end
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(payment_response_json.to_json)
      end

      it "charges the default payment method of that connection" do
        result = described_class.call(:create, payable)

        expect(result).to be_success
        expect(lago_client).to have_received(:post_with_response)
          .with(hash_including(card_token: "test_payment_method"), anything)
      end

      context "when the customer's default payment method is on another connection" do
        let(:default_payment_method) do
          create(:payment_method, customer:, payment_provider_customer: create(:stripe_customer, customer:), provider_method_id: "pm_stripe")
        end

        it "does not charge it" do
          result = described_class.call(:create, payable)

          expect(result).not_to be_success
          expect(result.error.resource).to eq("payment_method")
          expect(lago_client).not_to have_received(:post_with_response)
        end
      end
    end

    context "when there is no default payment method but the moneyhash customer has a legacy payment method id" do
      before do
        default_payment_method.update!(is_default: false)
        moneyhash_customer.update!(settings: moneyhash_customer.settings.merge("payment_method_id" => "legacy_mh_pm"))
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(payment_response_json.to_json)
      end

      it "processes the payment using the provider customer payment method id" do
        result = described_class.call(:create, payable)

        expect(result).to be_success
        expect(result.payment).to be_present
        expect(lago_client).to have_received(:post_with_response)
          .with(hash_including(card_token: "legacy_mh_pm"), anything)
      end
    end

    context "when payment should not be processed" do
      context "when payment already succeeded" do
        before { payable.update!(payment_status: :succeeded) }

        it "returns success without payment" do
          result = described_class.call(:create, payable)

          expect(result).to be_success
          expect(result.payment).to be_nil
        end
      end

      context "when moneyhash provider is missing" do
        before { moneyhash_provider.destroy }

        it "returns success without payment" do
          result = described_class.call(:create, payable)

          expect(result).to be_success
          expect(result.payment).to be_nil
        end
      end
    end

    context "when payment amount is zero" do
      before { payable.update!(amount_cents: 0) }

      it "marks payment as succeeded without processing" do
        result = described_class.call(:create, payable)

        expect(result).to be_success
        expect(result.payment).to be_nil
        expect(payable.reload.payment_status).to eq("succeeded")
      end
    end

    context "when payment should be processed" do
      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(payment_response_json.to_json)
      end

      it "increments payment attempts, creates a payment and updates payment statuses for payable and invoices" do
        result = described_class.call(:create, payable)

        expect(result).to be_success
        expect(result.payment).to be_present
        expect(result.payment).to have_attributes(status: "succeeded", payable_payment_status: "succeeded")
        expect(SendWebhookJob).to have_been_enqueued.with("payment.succeeded", result.payment).once
        expect(PaymentReceipts::CreateJob).not_to have_been_enqueued
        expect(result.payment.provider_payment_id).to eq(provider_payment_id)
        expect(payable.reload.payment_status).to eq("succeeded")
        payable.invoices.each do |invoice|
          expect(invoice.payment_status).to eq("succeeded")
        end
      end

      context "when the invoices snapshotted another connection with multi_connection" do
        let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }
        let(:other_provider) { create(:moneyhash_provider, organization:) }
        let(:moneyhash_customer) { create(:moneyhash_customer, customer:, payment_provider: other_provider) }

        before do
          [invoice_1, invoice_2].each do |invoice|
            create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: moneyhash_customer)
          end
        end

        it "records the payment against the provider and connection of the snapshot" do
          result = described_class.call(:create, payable)

          expect(result.payment).to have_attributes(
            payment_provider_id: other_provider.id,
            payment_provider_customer_id: moneyhash_customer.id
          )
        end
      end

      context "when API request fails" do
        before do
          allow(lago_client).to receive(:post_with_response)
            .and_raise(LagoHttpClient::HttpError.new(422, "error", "error_code"))
        end

        it "marks payment as failed" do
          result = described_class.call(:create, payable)

          expect(result).to be_success
          expect(result.payment).to be_nil
          expect(payable.reload.payment_status).to eq("failed")
          payable.invoices.each do |invoice|
            expect(invoice.payment_status).to eq("pending")
          end
        end
      end

      context "with an amount in a currency with 2 decimals" do
        let(:payable) do
          create(:payment_request, organization:, customer:, amount_cents: 12345, amount_currency: "USD", invoices: [invoice_1])
        end

        let(:invoice_1) do
          create(:invoice, organization:, customer:, total_amount_cents: 12345, currency: "USD", ready_for_payment_processing: true)
        end

        it "sends the amount with its cents as a JSON number" do
          described_class.call(:create, payable)

          expect(lago_client).to have_received(:post_with_response) do |params, _headers|
            expect(params[:amount]).to eq(123.45) # 12345 cents of USD, 2 decimals
            expect(params.to_json).to include('"amount":123.45')
          end
        end
      end

      context "with an amount in a currency with 3 decimals" do
        let(:payable) do
          create(:payment_request, organization:, customer:, amount_cents: 12345, amount_currency: "KWD", invoices: [invoice_1])
        end

        let(:invoice_1) do
          create(:invoice, organization:, customer:, total_amount_cents: 12345, currency: "KWD", ready_for_payment_processing: true)
        end

        it "sends the amount with its 3 decimals as a JSON number" do
          described_class.call(:create, payable)

          expect(lago_client).to have_received(:post_with_response) do |params, _headers|
            expect(params[:amount]).to eq(12.345) # 12345 fils of KWD, 3 decimals
            expect(params.to_json).to include('"amount":12.345')
          end
        end
      end

      context "with an amount in a currency without decimals" do
        let(:payable) do
          create(:payment_request, organization:, customer:, amount_cents: 12345, amount_currency: "JPY", invoices: [invoice_1])
        end

        let(:invoice_1) do
          create(:invoice, organization:, customer:, total_amount_cents: 12345, currency: "JPY", ready_for_payment_processing: true)
        end

        it "sends the amount without dividing it as a JSON number" do
          described_class.call(:create, payable)

          expect(lago_client).to have_received(:post_with_response) do |params, _headers|
            expect(params[:amount]).to eq(12345.0) # 12345 JPY, 0 decimals
            expect(params.to_json).to include('"amount":12345.0')
          end
        end
      end
    end

    context "when customer has a default payment method" do
      let(:default_payment_method) do
        create(:payment_method,
          customer:,
          payment_provider_customer: moneyhash_customer,
          provider_method_id: "pm_test_123")
      end

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(payment_response_json.to_json)
      end

      it "uses customer default payment_method provider_method_id as card_token" do
        described_class.call(:create, payable)

        expect(lago_client).to have_received(:post_with_response) do |params, _headers|
          expect(params[:card_token]).to eq("pm_test_123")
        end
      end
    end
  end

  describe ".call(:update_payment_status)" do
    let(:payment) do
      create(:payment,
        payment_provider: moneyhash_provider,
        provider_payment_id:,
        payable:,
        amount_cents: payable.total_amount_cents,
        amount_currency: payable.currency)
    end

    before do
      moneyhash_provider
      moneyhash_customer
      payable
      payment
      payment_response_json["data"]["custom_fields"]["lago_payable_id"] = payable.id
      payment_response_json["data"]["custom_fields"]["lago_payable_type"] = payable.class.name
    end

    context "when payment and payable belong to another organization" do
      it "does not update the payment nor the payable" do
        expect do
          described_class.call(
            :update_payment_status,
            organization_id: create(:organization).id,
            provider_payment_id: payment_response_json.dig("data", "id"),
            status: payment_response_json.dig("data", "status"),
            metadata: payment_response_json.dig("data", "custom_fields")
          )
        end.not_to change(Payment, :count)

        expect(payment.reload.status).not_to eq("succeeded")
        expect(payable.reload).not_to be_payment_succeeded
      end
    end

    context "when payment exists" do
      it "keeps the request pending while the payment is processing" do
        result = described_class.call(:update_payment_status, organization_id: organization.id, provider_payment_id:, status: "PENDING")

        expect(result).to be_success
        expect(payment.reload).to have_attributes(status: "processing", payable_payment_status: "pending")
        expect(payable.reload).to have_attributes(payment_status: "pending", ready_for_payment_processing: false)
        expect(SendWebhookJob).not_to have_been_enqueued.with("payment.succeeded", payment)
        expect(PaymentReceipts::CreateJob).not_to have_been_enqueued
      end

      it "updates payment, payable and invoices status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: payment_response_json.dig("data", "id"),
          status: payment_response_json.dig("data", "status"),
          metadata: payment_response_json.dig("data", "custom_fields")
        )

        expect(result).to be_success
        expect(result.payment).to have_attributes(status: "succeeded", payable_payment_status: "succeeded")
        expect(result.payment.provider_payment_id).to eq(payment_response_json.dig("data", "id"))
        expect(result.payable.payment_status).to eq("succeeded")
        [invoice_1, invoice_2].each do |invoice|
          expect(invoice.reload.payment_status).to eq("succeeded")
        end
      end
    end

    context "when payment does not exist" do
      let(:metadata) { {"lago_payable_id" => payable.id} }

      it "creates a new payment" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: "new_payment_id",
          status: "SUCCESSFUL",
          metadata:
        )

        expect(result).to be_success
        expect(result.payment).to be_present
        expect(result.payment.provider_payment_id).to eq("new_payment_id")
        expect(result.payment).to have_attributes(status: "succeeded", payable_payment_status: "succeeded")
        expect(result.payable.payment_status).to eq("succeeded")
        [invoice_1, invoice_2].each do |invoice|
          expect(invoice.reload.payment_status).to eq("succeeded")
        end
      end

      context "when payable is not found" do
        let(:metadata) { {"lago_payable_id" => "invalid_id"} }

        it "returns not found error" do
          result = described_class.call(
            :update_payment_status,
            organization_id: organization.id,
            provider_payment_id: "new_payment_id",
            status: "SUCCESSFUL",
            metadata:
          )

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("payment_request")
        end
      end
    end

    context "when payment already succeeded" do
      before do
        payable.update!(payment_status: :succeeded)
        payment.update!(status: :succeeded)
      end

      it "does not update the status" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: payment_response_json.dig("data", "id"),
          status: "FAILED",
          metadata: payment_response_json.dig("data", "custom_fields")
        )

        expect(result).to be_success
        expect(payment.reload.status).to eq("succeeded")
        expect(payable.reload.payment_status).to eq("succeeded")
      end
    end

    context "when a failed webhook arrives after the invoices were already paid through another path" do
      before do
        payable.payment_failed!
        invoice_1.payment_succeeded!
        invoice_2.payment_succeeded!
      end

      it "leaves already-succeeded invoices untouched" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: payment_response_json.dig("data", "id"),
          status: "FAILED",
          metadata: payment_response_json.dig("data", "custom_fields")
        )

        expect(result).to be_success
        expect(payment.reload.payable_payment_status).to eq("failed")
        expect(SendWebhookJob).not_to have_been_enqueued.with("payment.succeeded", payment)
        expect(invoice_1.reload).to be_payment_succeeded
        expect(invoice_2.reload).to be_payment_succeeded
      end
    end
  end
end
