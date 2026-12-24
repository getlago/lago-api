# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::MoneyhashService do
  let(:customer) { create(:customer, name: customer_name, organization:) }
  let(:moneyhash_provider) { create(:moneyhash_provider) }
  let(:organization) { moneyhash_provider.organization }
  let(:customer_name) { nil }

  let(:moneyhash_customer) do
    create(:moneyhash_customer, customer:, provider_customer_id: nil, payment_provider: moneyhash_provider)
  end

  describe ".call(:create)" do
    context "when provider_customer_id is already present" do
      before { moneyhash_customer.update(provider_customer_id: SecureRandom.uuid) }

      it "does not call moneyhash customers API" do
        expect_any_instance_of(described_class).not_to receive(:create_moneyhash_customer) # rubocop:disable RSpec/AnyInstance

        result = described_class.call(:create, moneyhash_customer)
        expect(result).to be_success
      end
    end

    context "when provider_customer_id is not present" do
      let(:moneyhash_result) { JSON.parse(File.read(Rails.root.join("spec/fixtures/moneyhash/create_customer.json"))) }
      let(:checkout_url_response) { JSON.parse(File.read(Rails.root.join("spec/fixtures/moneyhash/checkout_url_response.json"))) }

      let(:response) { instance_double(Net::HTTPOK) }
      let(:lago_client) { instance_double(LagoHttpClient::Client) }
      let(:endpoint) { "#{PaymentProviders::MoneyhashProvider.api_base_url}/api/v1.1/payments/intent/" }

      before do
        allow(LagoHttpClient::Client).to receive(:new).with(endpoint).and_return(lago_client)
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(checkout_url_response.to_json)
      end

      it "creates the moneyhash customer, checkout_url, and sends a success webhook" do
        allow_any_instance_of(described_class).to receive(:create_moneyhash_customer).and_return(moneyhash_result) # rubocop:disable RSpec/AnyInstance
        allow_any_instance_of(described_class).to receive(:deliver_success_webhook) # rubocop:disable RSpec/AnyInstance

        result = described_class.call(:create, moneyhash_customer)
        expect(result).to be_success
        expect(moneyhash_customer.reload.provider_customer_id).to eq(moneyhash_result["data"]["id"])
        expect(result.checkout_url).to eq("#{checkout_url_response["data"]["embed_url"]}?lago_request=generate_checkout_url")
      end
    end

    describe ".call(:update)" do
      it "returns a success result" do
        result = described_class.call(:update, moneyhash_customer)
        expect(result).to be_success
      end
    end

    describe ".call(:update_payment_method)" do
      let(:custom_fields) do
        {
          lago_mit: false,
          lago_mh_service: "Invoices::Payments::MoneyhashService",
          lago_payable_id: "b4e7e786-7716-4ca1-940d-3606ef971413",
          lago_customer_id: "36cfbd82-167d-448e-8c0b-63269347f8ac",
          lago_payable_type: "Invoice",
          lago_organization_id: "1f6edf98-9eb4-4baf-8c64-7c6be9d0b414"
        }.with_indifferent_access
      end

      let(:payment_method_id) { SecureRandom.uuid }

      let!(:moneyhash_customer) do
        create(:moneyhash_customer, customer:, provider_customer_id: SecureRandom.uuid)
      end

      it "does not update the payment method of a customer from another organization" do
        result = described_class.call(:update_payment_method,
          organization_id: create(:organization).id,
          customer_id: customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)

        expect(result).to be_success
        expect(result.moneyhash_customer).to be_nil
        expect(moneyhash_customer.reload.payment_method_id).to be_nil
      end

      it "updates the payment method for existing customer" do
        result = described_class.call(:update_payment_method,
          organization_id: organization.id,
          customer_id: customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)
        expect(result).to be_success
        expect(moneyhash_customer.reload.payment_method_id).to eq(payment_method_id)
      end

      it "deletes the payment method for existing customer" do
        moneyhash_customer.update(payment_method_id: SecureRandom.uuid)

        result = described_class.call(:update_payment_method,
          organization_id: organization.id,
          customer_id: customer.id,
          payment_method_id: nil)
        expect(result).to be_success
        expect(moneyhash_customer.reload.payment_method_id).to be_nil
      end

      it "overrides the payment method for existing customer" do
        moneyhash_customer.update(payment_method_id: SecureRandom.uuid)

        result = described_class.call(:update_payment_method,
          organization_id: organization.id,
          customer_id: customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)
        expect(result).to be_success
        expect(moneyhash_customer.reload.payment_method_id).to eq(payment_method_id)
      end

      it "returns result directly when lago_customer_id is not present" do
        custom_fields.delete("lago_customer_id")
        result = described_class.call(:update_payment_method,
          organization_id: organization.id,
          customer_id: customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)

        expect(result).to be_success
      end

      it "returns result directly when customer is not found" do
        custom_fields["lago_customer_id"] = SecureRandom.uuid

        result = described_class.call(:update_payment_method,
          organization_id: organization.id,
          customer_id: SecureRandom.uuid,
          payment_method_id: payment_method_id,
          metadata: custom_fields)

        expect(result).to be_success
      end

      it "returns a failure when moneyhash customer is not found" do
        customer = create(:customer, organization:)
        custom_fields["lago_customer_id"] = customer.id

        result = described_class.call(:update_payment_method,
          organization_id: organization.id,
          customer_id: customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)

        expect(result).to be_failure
        expect(result.error.to_s).to eq("moneyhash_customer_not_found")
      end

      it "creates a PaymentMethod record" do
        expect {
          described_class.call(:update_payment_method,
            organization_id: organization.id,
            customer_id: customer.id,
            payment_method_id: payment_method_id,
            metadata: custom_fields)
        }.to change(PaymentMethod, :count).by(1)

        payment_method = PaymentMethod.last
        expect(payment_method).to have_attributes(
          customer: customer,
          payment_provider_customer: moneyhash_customer,
          provider_method_id: payment_method_id,
          provider_method_type: "card",
          is_default: true
        )
      end

      it "returns the payment_method in the result" do
        result = described_class.call(:update_payment_method,
          organization_id: organization.id,
          customer_id: customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)

        expect(result).to be_success
        expect(result.payment_method).to be_present
        expect(result.payment_method.provider_method_id).to eq(payment_method_id)
      end

      context "when card_details is provided" do
        let(:card_details) do
          {
            brand: "Visa",
            last4: "4242",
            expiration_month: "12",
            expiration_year: "25",
            card_holder_name: "John Doe"
          }
        end

        it "stores card details in PaymentMethod.details" do
          result = described_class.call(:update_payment_method,
            organization_id: organization.id,
            customer_id: customer.id,
            payment_method_id: payment_method_id,
            metadata: custom_fields,
            card_details: card_details)

          expect(result).to be_success
          expect(result.payment_method.details).to include(
            "brand" => "Visa",
            "last4" => "4242",
            "expiration_month" => "12",
            "expiration_year" => "25",
            "card_holder_name" => "John Doe"
          )
        end
      end

      context "when card_details is empty" do
        it "does not call UpdateDetailsService" do
          allow(PaymentMethods::UpdateDetailsService).to receive(:call)

          described_class.call(:update_payment_method,
            organization_id: organization.id,
            customer_id: customer.id,
            payment_method_id: payment_method_id,
            metadata: custom_fields,
            card_details: {})

          expect(PaymentMethods::UpdateDetailsService).not_to have_received(:call)
        end
      end

      it "finds existing PaymentMethod instead of creating duplicate" do
        existing_payment_method = create(
          :payment_method,
          customer:,
          payment_provider_customer: moneyhash_customer,
          provider_method_id: payment_method_id,
          is_default: false
        )

        expect {
          described_class.call(:update_payment_method,
            organization_id: organization.id,
            customer_id: customer.id,
            payment_method_id: payment_method_id,
            metadata: custom_fields)
        }.not_to change(PaymentMethod, :count)

        expect(existing_payment_method.reload.is_default).to be(true)
      end

      it "does not create PaymentMethod when payment_method_id is nil" do
        expect {
          described_class.call(:update_payment_method,
            organization_id: organization.id,
            customer_id: customer.id,
            payment_method_id: nil,
            metadata: custom_fields)
        }.not_to change(PaymentMethod, :count)
      end
    end

    describe ".call(:generate_checkout_url) currency fallback" do
      let(:lago_client) { instance_double(LagoHttpClient::Client) }
      let(:checkout_url_response) { JSON.parse(File.read(Rails.root.join("spec/fixtures/moneyhash/checkout_url_response.json"))) }
      let(:response) { instance_double(Net::HTTPOK) }

      before do
        allow(LagoHttpClient::Client).to receive(:new)
          .with("#{PaymentProviders::MoneyhashProvider.api_base_url}/api/v1.1/payments/intent/")
          .and_return(lago_client)
        allow(lago_client).to receive(:post_with_response).and_return(response)
        allow(response).to receive(:body).and_return(checkout_url_response.to_json)
      end

      context "when customer has no currency" do
        let(:customer) { create(:customer, name: customer_name, organization:, currency: nil) }

        it "falls back to the organization default currency" do
          described_class.call(:generate_checkout_url, moneyhash_customer, send_webhook: false)
          expect(lago_client).to have_received(:post_with_response).with(
            hash_including(amount_currency: organization.default_currency),
            anything
          )
        end
      end

      context "when Moneyhash refuses the checkout" do
        let(:http_error) { LagoHttpClient::HttpError.new(422, {status: {code: 422}}.to_json, "https://moneyhash.test") }

        before { allow(lago_client).to receive(:post_with_response).and_raise(http_error) }

        it "returns a third-party failure" do
          result = described_class.call(:generate_checkout_url, moneyhash_customer, send_webhook: false)

          expect(result.error).to be_a(BaseService::ThirdPartyFailure)
          expect(result.error).to have_attributes(third_party: "Moneyhash", error_code: 422, error_message: http_error.message)
        end
      end
    end

    describe ".call(:delete_payment_method)" do
      let(:custom_fields) do
        {
          lago_customer_id: customer.id
        }.with_indifferent_access
      end

      let(:payment_method_id) { SecureRandom.uuid }

      let!(:moneyhash_customer) do
        create(:moneyhash_customer, customer:, provider_customer_id: SecureRandom.uuid, payment_method_id:)
      end

      it "does not clear the payment method of a customer from another organization" do
        result = described_class.call(:delete_payment_method,
          organization_id: create(:organization).id,
          customer_id: customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)

        expect(result).to be_success
        expect(result.moneyhash_customer).to be_nil
        expect(moneyhash_customer.reload.payment_method_id).to eq(payment_method_id)
      end

      it "clears the default payment_method_id when it matches" do
        result = described_class.call(:delete_payment_method,
          organization_id: organization.id,
          customer_id: customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)

        expect(result).to be_success
        expect(moneyhash_customer.reload.payment_method_id).to be_nil
      end

      it "does not clear payment_method_id when it does not match" do
        other_payment_method_id = SecureRandom.uuid

        result = described_class.call(:delete_payment_method,
          organization_id: organization.id,
          customer_id: customer.id,
          payment_method_id: other_payment_method_id,
          metadata: custom_fields)

        expect(result).to be_success
        expect(moneyhash_customer.reload.payment_method_id).to eq(payment_method_id)
      end

      context "when the customer has a payment method" do
        let!(:payment_method) do
          create(
            :payment_method,
            customer:,
            payment_provider_customer: moneyhash_customer,
            provider_method_id: payment_method_id
          )
        end

        it "soft-deletes the PaymentMethod record" do
          expect {
            described_class.call(:delete_payment_method,
              organization_id: organization.id,
              customer_id: customer.id,
              payment_method_id: payment_method_id,
              metadata: custom_fields)
          }.to change { payment_method.reload.discarded? }.from(false).to(true)
        end

        it "does not fail when PaymentMethod record does not exist" do
          payment_method.destroy!

          result = described_class.call(:delete_payment_method,
            organization_id: organization.id,
            customer_id: customer.id,
            payment_method_id: payment_method_id,
            metadata: custom_fields)

          expect(result).to be_success
        end
      end

      it "returns a failure when moneyhash customer is not found" do
        other_customer = create(:customer, organization:)
        custom_fields["lago_customer_id"] = other_customer.id

        result = described_class.call(:delete_payment_method,
          organization_id: organization.id,
          customer_id: other_customer.id,
          payment_method_id: payment_method_id,
          metadata: custom_fields)

        expect(result).to be_failure
        expect(result.error.to_s).to eq("moneyhash_customer_not_found")
      end
    end
  end

  describe "#headers" do
    subject(:api_key_header) do
      service = described_class.new
      service.instance_variable_set(:@moneyhash_customer, moneyhash_customer)
      service.__send__(:headers)["x-Api-Key"]
    end

    it "sends the API key of the payment provider" do
      expect(api_key_header).to eq(moneyhash_provider.api_key)
    end

    context "when the connection's provider is not the customer's payment provider" do
      let(:customer_moneyhash_provider) { create(:moneyhash_provider, organization:) }
      let(:customer) do
        create(:customer, organization:, payment_provider: "moneyhash", payment_provider_code: customer_moneyhash_provider.code)
      end

      it "sends the API key of the customer's payment provider" do
        expect(api_key_header).to eq(customer_moneyhash_provider.api_key)
      end

      context "with multi_connection" do
        before { organization.enable_feature_flag!(:multi_connection) }

        it "sends the API key of the connection's provider" do
          expect(api_key_header).to eq(moneyhash_provider.api_key)
        end

        context "when the customer also has a connection to its payment provider", skip: "Needs payment_provider_customers unique on (customer_id, payment_provider_id) instead of (customer_id, type)." do
          before { create(:moneyhash_customer, customer:, payment_provider: customer_moneyhash_provider, is_default: true) }

          it "sends the API key of the given connection's provider" do
            expect(api_key_header).to eq(moneyhash_provider.api_key)
          end
        end
      end
    end
  end
end
