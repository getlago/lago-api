# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Payments::MoneyhashService do
  let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :subscription, payment_status: :pending) }
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:moneyhash_provider) { create(:moneyhash_provider, organization:) }
  let(:moneyhash_customer) { create(:moneyhash_customer, customer:, payment_provider: moneyhash_provider) }

  let(:intent_processed_json) { JSON.parse(File.read(Rails.root.join("spec/fixtures/moneyhash/intent.processed.json"))) }
  let(:provider_payment_id) { intent_processed_json.dig("data", "id") }

  let(:mh_provider_service) { PaymentProviders::MoneyhashService.new }

  let(:payment_url_response) { JSON.parse(File.read(Rails.root.join("spec/fixtures/moneyhash/checkout_url_response.json"))) }

  describe ".call(:update_payment_status)" do
    before do
      intent_processed_json["data"]["intent"]["custom_fields"]["lago_payable_id"] = invoice.id

      moneyhash_provider
      moneyhash_customer
    end

    context "when the invoice belongs to another organization" do
      it "does not create a payment nor update the invoice" do
        expect do
          described_class.call(
            :update_payment_status,
            organization_id: create(:organization).id,
            provider_payment_id: intent_processed_json.dig("data", "intent_id"),
            status: "SUCCESSFUL",
            metadata: intent_processed_json.dig("data", "intent", "custom_fields")
          )
        end.not_to change(Payment, :count)

        expect(invoice.reload.payment_status).not_to eq("succeeded")
      end
    end

    context "when the existing payment belongs to another organization" do
      let!(:payment) do
        create(:payment, payable: invoice, payment_provider: moneyhash_provider,
          provider_payment_id: intent_processed_json.dig("data", "intent_id"), status: "pending")
      end

      it "does not update the payment nor the invoice" do
        described_class.call(
          :update_payment_status,
          organization_id: create(:organization).id,
          provider_payment_id: intent_processed_json.dig("data", "intent_id"),
          status: "SUCCESSFUL",
          metadata: intent_processed_json.dig("data", "intent", "custom_fields")
        )

        expect(payment.reload.status).to eq("pending")
        expect(invoice.reload.payment_status).not_to eq("succeeded")
      end
    end

    it "creates a payment and updates the invoice payment status" do
      result = described_class.call(
        :update_payment_status,
        organization_id: organization.id,
        provider_payment_id: intent_processed_json.dig("data", "intent_id"),
        status: "SUCCESSFUL",
        metadata: intent_processed_json.dig("data", "intent", "custom_fields")
      ).raise_if_error!

      expect(result).to be_success
      expect(result.payment.status).to eq("succeeded")
      expect(result.payment.provider_payment_id).to eq(intent_processed_json.dig("data", "intent_id"))
      expect(result.payment.payable_payment_status).to eq("succeeded")
      expect(result.invoice.payment_status).to eq("succeeded")
      expect(result.invoice.payment_attempts).to eq(1)
    end

    context "when the invoice snapshotted another connection with multi_connection" do
      let(:other_provider) { create(:moneyhash_provider, organization:) }
      let(:moneyhash_customer) { create(:moneyhash_customer, customer:, payment_provider: other_provider) }

      before do
        organization.enable_feature_flag!(:multi_connection)
        create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: moneyhash_customer)
      end

      it "records the payment against the provider and connection of the snapshot" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: intent_processed_json.dig("data", "intent_id"),
          status: "SUCCESSFUL",
          metadata: intent_processed_json.dig("data", "intent", "custom_fields")
        ).raise_if_error!

        expect(result.payment).to have_attributes(
          payment_provider_id: other_provider.id,
          payment_provider_customer_id: moneyhash_customer.id
        )
      end
    end

    it "enqueues a SendWebhookJob for payment.succeeded" do
      expect do
        described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: intent_processed_json.dig("data", "intent_id"),
          status: "SUCCESSFUL",
          metadata: intent_processed_json.dig("data", "intent", "custom_fields")
        )
      end.to have_enqueued_job(SendWebhookJob).with("payment.succeeded", Payment)
    end

    context "when amount_cents kwarg is provided" do
      it "records the Payment with that amount, not the invoice total" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: intent_processed_json.dig("data", "intent_id"),
          status: "SUCCESSFUL",
          amount_cents: 4242,
          metadata: intent_processed_json.dig("data", "intent", "custom_fields")
        ).raise_if_error!

        expect(result.payment.amount_cents).to eq(4242)
      end
    end

    context "when amount_cents kwarg is not provided" do
      it "falls back to the invoice's total amount" do
        result = described_class.call(
          :update_payment_status,
          organization_id: organization.id,
          provider_payment_id: intent_processed_json.dig("data", "intent_id"),
          status: "SUCCESSFUL",
          metadata: intent_processed_json.dig("data", "intent", "custom_fields")
        ).raise_if_error!

        expect(result.payment.amount_cents).to eq(invoice.total_amount_cents)
      end
    end
  end

  describe ".call(:generate_payment_url)" do
    let(:response) { instance_double(Net::HTTPOK) }
    let(:lago_client) { instance_double(LagoHttpClient::Client) }
    let(:endpoint) { "#{PaymentProviders::MoneyhashProvider.api_base_url}/api/v1.1/payments/intent/" }
    let(:payment_intent) { create(:payment_intent) }

    before do
      allow(LagoHttpClient::Client).to receive(:new).with(endpoint).and_return(lago_client)
      allow(lago_client).to receive(:post_with_response).and_return(response)
      allow(response).to receive(:body).and_return(payment_url_response.to_json)

      moneyhash_provider
      moneyhash_customer
    end

    it "generates the payment url" do
      result = described_class.call(:generate_payment_url, invoice, payment_intent)
      expect(result).to be_success
      expect(result.payment_url).to eq("#{payment_url_response.dig("data", "embed_url")}?lago_request=generate_payment_url")
    end

    context "with an amount in a currency with 2 decimals" do
      let(:invoice) do
        create(:invoice, organization:, customer:, invoice_type: :subscription, payment_status: :pending,
          total_amount_cents: 12345, currency: "USD")
      end

      it "sends the amount with its cents as a JSON number" do
        described_class.call(:generate_payment_url, invoice, payment_intent)

        expect(lago_client).to have_received(:post_with_response) do |params, _headers|
          expect(params[:amount]).to eq(123.45) # 12345 cents of USD, 2 decimals
          expect(params.to_json).to include('"amount":123.45')
        end
      end
    end

    context "with an amount in a currency with 3 decimals" do
      let(:invoice) do
        create(:invoice, organization:, customer:, invoice_type: :subscription, payment_status: :pending,
          total_amount_cents: 12345, currency: "KWD")
      end

      it "sends the amount with its 3 decimals as a JSON number" do
        described_class.call(:generate_payment_url, invoice, payment_intent)

        expect(lago_client).to have_received(:post_with_response) do |params, _headers|
          expect(params[:amount]).to eq(12.345) # 12345 fils of KWD, 3 decimals
          expect(params.to_json).to include('"amount":12.345')
        end
      end
    end

    context "with an amount in a currency without decimals" do
      let(:invoice) do
        create(:invoice, organization:, customer:, invoice_type: :subscription, payment_status: :pending,
          total_amount_cents: 12345, currency: "JPY")
      end

      it "sends the amount without dividing it as a JSON number" do
        described_class.call(:generate_payment_url, invoice, payment_intent)

        expect(lago_client).to have_received(:post_with_response) do |params, _headers|
          expect(params[:amount]).to eq(12345.0) # 12345 JPY, 0 decimals
          expect(params.to_json).to include('"amount":12345.0')
        end
      end
    end

    context "when Moneyhash refuses the payment" do
      let(:http_error) { LagoHttpClient::HttpError.new(422, {status: {code: 422}}.to_json, endpoint) }

      before { allow(lago_client).to receive(:post_with_response).and_raise(http_error) }

      it "returns a third-party failure, whose webhook the caller delivers" do
        result = nil

        expect { result = described_class.call(:generate_payment_url, invoice, payment_intent) }
          .not_to have_enqueued_job(SendWebhookJob)
        expect(result.error).to be_a(BaseService::ThirdPartyFailure)
        expect(result.error).to have_attributes(third_party: "Moneyhash", error_code: 422, error_message: http_error.message)
      end
    end
  end
end
