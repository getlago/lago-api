# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::Webhooks::SetupIntentSucceededService do
  subject(:webhook_service) { described_class.new(organization_id: organization.id, event:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }

  let(:event) { Stripe::Event.construct_from(JSON.parse(event_json)) }
  let(:provider_customer_id) { event.data.object.customer }
  let(:payment_method_id) { event.data.object.payment_method }

  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:stripe_customer) do
    create(:stripe_customer, payment_provider: stripe_provider, customer:, provider_customer_id:)
  end

  before do
    stripe_customer

    stub_request(:get, "https://api.stripe.com/v1/payment_methods/#{payment_method_id}")
      .to_return(status: 200, body: payment_method, headers: {})
  end

  ["2020-08-27", "2025-04-30.basil"].each do |version|
    let(:payment_method) { get_stripe_fixtures("retrieve_payment_method_response.json", version:) }

    describe "#call" do
      context "when stripe customer id is nil" do
        let(:event_json) { get_stripe_fixtures("webhooks/setup_intent_succeeded.json", version:) }

        it "returns an empty result" do
          result = webhook_service.call

          expect(result).to be_success
          expect(result.payment_method).to be_nil
        end
      end

      context "when the stripe customer only uses a shared payment token" do
        let(:event_json) do
          get_stripe_fixtures("webhooks/setup_intent_succeeded.json", version:) do |h|
            h[:data][:object][:customer] = "cus_123" if h[:data][:object][:customer].nil?
          end
        end
        let(:stripe_customer) do
          create(:stripe_customer, payment_provider: stripe_provider, customer:, provider_customer_id:, provider_payment_methods: %w[shared_payment_token])
        end

        it "touches neither Stripe nor the customer" do
          result = webhook_service.call

          expect(result).to be_success
          expect(result.payment_method).to be_nil
          expect(customer.payment_methods).to be_empty
          expect(a_request(:post, %r{/v1/customers/})).not_to have_been_made
        end
      end

      context "when payment method has no customer" do
        let(:event_json) do
          get_stripe_fixtures("webhooks/setup_intent_succeeded.json", version:) do |h|
            h[:data][:object][:customer] = "cus_123" if h[:data][:object][:customer].nil?
          end
        end
        let(:payment_method) do
          get_stripe_fixtures("retrieve_payment_method_response.json", version:) do |h|
            h[:customer] = nil
          end
        end

        it "returns an empty result" do
          result = webhook_service.call

          expect(result).to be_success
          expect(result.payment_method).to be_nil
        end
      end

      context "when provider customer id is set" do
        let(:event_json) do
          get_stripe_fixtures("webhooks/setup_intent_succeeded.json", version:) do |h|
            h[:data][:object][:customer] = "cus_123" if h[:data][:object][:customer].nil?
          end
        end

        before do
          allow(Stripe::Customer).to receive(:update).and_return(true)
        end

        it "updates provider default payment method" do
          result = webhook_service.call

          expect(result).to be_success
          expect(result.payment_method_id).to start_with("pm_")
          expect(result.payment_method_id).to eq(payment_method_id)
          expect(result.stripe_customer).to eq(stripe_customer)
          expect(result.stripe_customer.payment_method_id).to eq(payment_method_id)

          expect(Stripe::Customer).to have_received(:update).with(
            provider_customer_id,
            {invoice_settings: {default_payment_method: payment_method_id}},
            {api_key: stripe_provider.secret_key}
          )
        end

        it "create a customer payment_method" do
          expect { webhook_service.call }.to change(PaymentMethod, :count).by(1)
        end

        context "when the connection's Stripe account is not the customer's payment provider" do
          let(:customer_stripe_provider) { create(:stripe_provider, organization:, code: "stripe_customer") }
          let(:customer) do
            create(:customer, organization:, payment_provider: "stripe", payment_provider_code: customer_stripe_provider.code)
          end

          it "calls Stripe with the account of the customer's payment provider" do
            webhook_service.call

            expect(Stripe::Customer).to have_received(:update)
              .with(provider_customer_id, anything, {api_key: customer_stripe_provider.secret_key})
          end

          context "with multi_connection" do
            let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

            it "calls Stripe with the account of the connection" do
              webhook_service.call

              expect(Stripe::Customer).to have_received(:update)
                .with(provider_customer_id, anything, {api_key: stripe_provider.secret_key})
            end
          end
        end

        it "create a customer payment_method with details" do
          result = webhook_service.call

          payment_method = customer.payment_methods.order(created_at: :desc).first

          expect(result).to be_success
          expect(payment_method).not_to be_nil
          expect(payment_method.customer).to eq(customer)
          expect(payment_method.provider_method_id).to eq(payment_method_id)
          expect(payment_method.details["type"]).to eq("card")
          expect(payment_method.details["last4"]).to eq("4242")
          expect(payment_method.details["brand"]).to eq("visa")
          expect(payment_method.details["expiration_month"]).to be_present
          expect(payment_method.details["expiration_year"]).to be_present
        end

        context "when payment method type is not card" do
          let(:payment_method) do
            get_stripe_fixtures("retrieve_payment_method_response.json", version:) do |h|
              h[:type] = "sepa_debit"
              h.delete(:card)
              h[:sepa_debit] = {country: "FR", last4: "3000", bank_code: "1234"}
            end
          end

          it "creates a payment method with nil card details" do
            result = webhook_service.call

            payment_method = customer.payment_methods.order(created_at: :desc).first

            expect(result).to be_success
            expect(payment_method).not_to be_nil
            expect(payment_method.details["type"]).to eq("sepa_debit")
            expect(payment_method.details["last4"]).to be_nil
            expect(payment_method.details["brand"]).to be_nil
            expect(payment_method.details["expiration_month"]).to be_nil
            expect(payment_method.details["expiration_year"]).to be_nil
          end
        end
      end

      context "when the customer is deleted while the webhook is processed" do
        let(:event_json) do
          get_stripe_fixtures("webhooks/setup_intent_succeeded.json", version:) do |h|
            h[:data][:object][:customer] = "cus_123" if h[:data][:object][:customer].nil?
          end
        end

        before do
          allow(Stripe::Customer).to receive(:update).and_return(true)

          # The link lookup finds the customer kept, then the customer is deleted before it is loaded.
          allow(PaymentProviderCustomers::StripeCustomer).to receive(:by_provider_id_from_organization).and_wrap_original do |method, *args|
            link = method.call(*args).first
            Customer.find(customer.id).discard!
            PaymentProviderCustomers::StripeCustomer.where(id: link.id)
          end
        end

        it "succeeds without calling Stripe or updating the payment method" do
          result = webhook_service.call

          expect(result).to be_success
          expect(result.payment_method_id).to be_nil
          expect(a_request(:get, %r{/v1/payment_methods/})).not_to have_been_made
          expect(Stripe::Customer).not_to have_received(:update)
          expect(stripe_customer.reload.payment_method_id).to be_nil
          expect(PaymentMethod.where(customer_id: customer.id)).to be_empty
        end
      end

      context "when the customer was deleted before the webhook" do
        let(:event_json) do
          get_stripe_fixtures("webhooks/setup_intent_succeeded.json", version:) do |h|
            h[:data][:object][:customer] = "cus_123" if h[:data][:object][:customer].nil?
            h[:data][:object][:metadata] = {lago_customer_id: customer.id}
          end
        end

        before do
          allow(Stripe::Customer).to receive(:update).and_return(true)
          Customer.find(customer.id).discard!
        end

        it "succeeds without calling Stripe or updating the payment method" do
          result = webhook_service.call

          expect(result).to be_success
          expect(result.payment_method_id).to be_nil
          expect(a_request(:get, %r{/v1/payment_methods/})).not_to have_been_made
          expect(Stripe::Customer).not_to have_received(:update)
          expect(stripe_customer.reload.payment_method_id).to be_nil
          expect(PaymentMethod.where(customer_id: customer.id)).to be_empty
        end
      end

      context "when stripe customer is not found" do
        let(:event_json) do
          get_stripe_fixtures("webhooks/setup_intent_succeeded.json", version:) do |h|
            h[:data][:object][:customer] = "cus_666" if h[:data][:object][:customer].nil?
            h[:data][:object][:metadata] = metadata
          end
        end
        let(:stripe_customer) do
          create(:stripe_customer, payment_provider: stripe_provider, customer:, provider_customer_id: "cus_123")
        end

        context "when metadata is empty" do
          let(:metadata) { {} }

          it "returns an empty result" do
            result = webhook_service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end

        context "when customer in metadata exists in another organization" do
          let(:customer) { create(:customer, organization: create(:organization)) }
          let(:metadata) { {lago_customer_id: customer.id} }

          it "returns an empty result" do
            result = webhook_service.call

            expect(result).to be_success
            expect(result.payment_method).to be_nil
          end
        end

        context "when customer in metadata exists in this org" do
          let(:metadata) { {lago_customer_id: customer.id} }

          context "when is linked to another stripe customer" do
            it "returns an empty result" do
              result = webhook_service.call

              expect(result).to be_success
              expect(result.payment_method).to be_nil
            end
          end

          context "when is not linked to another stripe customer" do
            let(:stripe_customer) { nil }

            it "returns a not found error" do
              result = webhook_service.call

              expect(result).not_to be_success
              expect(result.error).to be_a(BaseService::NotFoundFailure)
              expect(result.error.message).to eq("stripe_customer_not_found")
            end
          end
        end
      end
    end
  end
end
