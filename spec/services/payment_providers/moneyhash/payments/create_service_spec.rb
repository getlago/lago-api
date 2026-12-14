# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Moneyhash::Payments::CreateService do
  let_it_be(:organization) { create(:organization) }
  let(:moneyhash_provider) { create(:moneyhash_provider, organization:) }
  let(:moneyhash_customer) { create(:moneyhash_customer, customer:, payment_provider: moneyhash_provider) }
  let(:reference) { "1234567890" }
  let(:metadata) { {} }
  let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :subscription) }
  let(:payment) { create(:payment, payable: invoice, payment_provider: moneyhash_provider, payment_provider_customer: moneyhash_customer) }
  let(:failure_response) { JSON.parse(File.read("spec/fixtures/moneyhash/recurring_mit_payment_failure_response.json")) }
  let(:success_response) { JSON.parse(File.read("spec/fixtures/moneyhash/recurring_mit_payment_success_response.json")) }
  let(:lago_client) { instance_double(LagoHttpClient::Client) }
  let(:response) { instance_double(Net::HTTPOK) }
  let(:endpoint) { "#{PaymentProviders::MoneyhashProvider.api_base_url}/api/v1.1/payments/intent/" }

  let_it_be(:customer) { create(:customer, organization:) }

  describe "#call" do
    before do
      allow(LagoHttpClient::Client).to receive(:new).with(endpoint).and_return(lago_client)
    end

    context "when payment succeeds" do
      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(success_response.to_json)
      end

      it "returns success with payment details" do
        result = described_class.call(payment:, reference:, metadata:)

        expect(result).to be_success
        expect(result.payment).to have_attributes(
          status: "PROCESSED",
          provider_payment_id: success_response.dig("data", "id"),
          payable_payment_status: "succeeded"
        )
      end

      context "when the invoice snapshotted another connection than the customer's" do
        let(:organization) { create(:organization) }
        let(:customer) do
          create(:customer, organization:, payment_provider: "moneyhash", payment_provider_code: moneyhash_provider.code)
        end
        let(:other_provider) { create(:moneyhash_provider, organization:) }
        let(:moneyhash_customer) { create(:moneyhash_customer, customer:, payment_provider: other_provider) }

        before do
          create(:invoice_connection, invoice:, category: :payment, payment_provider_customer: moneyhash_customer)
        end

        context "with multi_connection" do
          before { organization.enable_feature_flag!(:multi_connection) }

          it "creates the payment through the provider of the snapshot" do
            described_class.call(payment:, reference:, metadata:)

            expect(lago_client).to have_received(:post_with_response)
              .with(hash_including(flow_id: other_provider.flow_id), hash_including("x-Api-Key" => other_provider.api_key))
          end
        end

        context "without multi_connection" do
          it "ignores the snapshot and creates the payment through the customer's provider" do
            described_class.call(payment:, reference:, metadata:)

            expect(lago_client).to have_received(:post_with_response)
              .with(hash_including(flow_id: moneyhash_provider.flow_id), hash_including("x-Api-Key" => moneyhash_provider.api_key))
          end
        end
      end
    end

    context "when payment fails" do
      before do
        allow(lago_client).to receive(:post_with_response)
          .and_raise(LagoHttpClient::HttpError.new(400, failure_response, ""))
      end

      it "returns failure with error details" do
        result = described_class.call(payment:, reference:, metadata:)

        expect(result).to be_failure
        expect(result.error_code).to eq(400)
        expect(result.error_message).to eq(failure_response)
      end
    end

    context "when the amount has cents" do
      let(:payment) do
        create(:payment, payable: invoice, payment_provider: moneyhash_provider, payment_provider_customer: moneyhash_customer, amount_cents: 12345, amount_currency: "USD")
      end

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(success_response.to_json)
      end

      it "sends the amount with its cents as a JSON number" do
        described_class.call(payment:, reference:, metadata:)

        expect(lago_client).to have_received(:post_with_response) do |params, _headers|
          expect(params[:amount]).to eq(123.45) # 12345 cents of USD, 2 decimals
          expect(params.to_json).to include('"amount":123.45')
        end
      end
    end

    context "when the currency has 3 decimals" do
      let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :subscription, currency: "KWD") }
      let(:payment) do
        create(:payment, payable: invoice, payment_provider: moneyhash_provider, payment_provider_customer: moneyhash_customer, amount_cents: 12345, amount_currency: "KWD")
      end

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(success_response.to_json)
      end

      it "sends the amount with 3 decimals as a JSON number" do
        described_class.call(payment:, reference:, metadata:)

        expect(lago_client).to have_received(:post_with_response) do |params, _headers|
          expect(params[:amount]).to eq(12.345) # 12345 fils of KWD, 3 decimals
          expect(params.to_json).to include('"amount":12.345')
        end
      end
    end

    context "when the currency has no decimals" do
      let(:invoice) { create(:invoice, organization:, customer:, invoice_type: :subscription, currency: "JPY") }
      let(:payment) do
        create(:payment, payable: invoice, payment_provider: moneyhash_provider, payment_provider_customer: moneyhash_customer, amount_cents: 12345, amount_currency: "JPY")
      end

      before do
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(success_response.to_json)
      end

      it "sends the amount without decimals as a JSON number" do
        described_class.call(payment:, reference:, metadata:)

        expect(lago_client).to have_received(:post_with_response) do |params, _headers|
          expect(params[:amount]).to eq(12345.0) # 12345 JPY, 0 decimals
          expect(params.to_json).to include('"amount":12345.0')
        end
      end
    end

    context "when payment has a payment method" do
      let(:payment_method) do
        create(:payment_method,
          customer:,
          payment_provider_customer: moneyhash_customer,
          provider_method_id: "pm_test_123")
      end

      before do
        payment.update!(payment_method:)
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(success_response.to_json)
      end

      it "uses payment_method provider_method_id as card_token" do
        described_class.call(payment:, reference:, metadata:)

        expect(lago_client).to have_received(:post_with_response) do |params, _headers|
          expect(params[:card_token]).to eq("pm_test_123")
        end
      end
    end
  end
end
