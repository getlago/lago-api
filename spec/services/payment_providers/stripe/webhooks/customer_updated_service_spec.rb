# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviders::Stripe::Webhooks::CustomerUpdatedService do
  subject(:webhook_service) { described_class.new(organization_id: organization.id, event:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }

  let(:event) { Stripe::Event.construct_from(JSON.parse(event_json)) }
  let(:provider_customer_id) { event.data.object.id }
  let(:payment_method_id) { event.data.object.default_source }

  let(:stripe_provider) { create(:stripe_provider, organization:) }
  let(:stripe_customer) do
    create(:stripe_customer, payment_provider: stripe_provider, customer:, provider_customer_id:)
  end

  before { stripe_customer }

  ["2020-08-27", "2025-04-30.basil"].each do |version|
    describe "#call" do
      let(:event_json) { get_stripe_fixtures("webhooks/customer_updated.json", version:) }

      it "updates the customer payment method" do
        result = webhook_service.call

        expect(result).to be_success
        expect(result.stripe_customer.payment_method_id).to eq(payment_method_id)
      end

      context "when the stripe customer only uses a shared payment token" do
        let(:stripe_customer) do
          create(:stripe_customer, payment_provider: stripe_provider, customer:, provider_customer_id:, provider_payment_methods: %w[shared_payment_token])
        end

        it "records no payment method" do
          result = webhook_service.call

          expect(result).to be_success
          expect(stripe_customer.reload.payment_method_id).to be_nil
          expect(customer.payment_methods).to be_empty
        end
      end

      context "when the customer has a payment method" do
        before do
          create(:payment_method, customer:, payment_provider_customer: stripe_customer, provider_method_id: "pm_updateMe")
        end

        it "updates the associated customer payment method" do
          # TODO
          # Does "2025-04-30.basil" do not has the provider_method_id??
          next if payment_method_id.nil?

          result = webhook_service.call

          expect(result).to be_success
          expect(result.payment_method).not_to be_nil
          expect(result.payment_method.provider_method_id).to eq(payment_method_id)
        end
      end

      context "when the customer is deleted while the webhook is processed" do
        before do
          # The link lookup finds the customer kept, then the customer is deleted before its payment method is updated.
          allow(PaymentProviderCustomers::Stripe::UpdatePaymentMethodService).to receive(:call).and_wrap_original do |method, **args|
            Customer.find(customer.id).discard!
            method.call(**args)
          end
        end

        it "succeeds without updating the payment method" do
          result = webhook_service.call

          expect(result).to be_success
          expect(stripe_customer.reload.payment_method_id).to be_nil
          expect(PaymentMethod.where(customer_id: customer.id)).to be_empty
        end
      end

      context "when the customer is deleted right after the link lookup" do
        before do
          # The link is found while the customer is kept, then the customer is deleted before it is loaded.
          allow(PaymentProviderCustomers::StripeCustomer).to receive(:by_provider_id_from_organization).and_wrap_original do |method, *args|
            link = method.call(*args).first
            Customer.find(customer.id).discard!
            PaymentProviderCustomers::StripeCustomer.where(id: link.id)
          end
        end

        it "succeeds without updating the payment method" do
          result = webhook_service.call

          expect(result).to be_success
          expect(stripe_customer.reload.payment_method_id).to be_nil
          expect(PaymentMethod.where(customer_id: customer.id)).to be_empty
        end

        it "does not raise through the event handler" do
          expect { PaymentProviders::Stripe::HandleEventService.call(organization:, event_json:) }.not_to raise_error

          expect(stripe_customer.reload.payment_method_id).to be_nil
          expect(PaymentMethod.where(customer_id: customer.id)).to be_empty
        end
      end

      context "when the customer was deleted before the webhook" do
        let(:event_json) do
          get_stripe_fixtures("webhooks/customer_updated.json", version:) do |h|
            h["data"]["object"]["metadata"] = {lago_customer_id: customer.id}
          end
        end

        before { Customer.find(customer.id).discard! }

        it "succeeds without updating the payment method" do
          result = webhook_service.call

          expect(result).to be_success
          expect(result.stripe_customer).to be_nil
          expect(stripe_customer.reload.payment_method_id).to be_nil
          expect(PaymentMethod.where(customer_id: customer.id)).to be_empty
        end
      end

      context "when updating the payment method fails for another reason" do
        before do
          allow(PaymentProviderCustomers::Stripe::UpdatePaymentMethodService).to receive(:call)
            .and_return(BaseService::Result.new.service_failure!(code: "other_error", message: "Other error"))
        end

        it "returns the failure" do
          result = webhook_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ServiceFailure)
          expect(result.error.code).to eq("other_error")
        end
      end

      context "when customer is not found" do
        let(:provider_customer_id) { "cus_InvaLid" }

        it "returns an empty result" do
          result = webhook_service.call

          expect(result).to be_success
          expect(result.stripe_customer).to be_nil
        end

        context "when stripe customer is deleted" do
          let(:stripe_customer) do
            create(:stripe_customer, :deleted, payment_provider: stripe_provider, customer:, provider_customer_id:)
          end

          it "returns an empty result" do
            result = webhook_service.call

            expect(result).to be_success
            expect(result.stripe_customer).to be_nil
          end
        end

        context "when customer in metadata is not found" do
          let(:event_json) do
            get_stripe_fixtures("webhooks/customer_updated.json", version:) do |h|
              h["data"]["object"]["metadata"] = {
                lago_customer_id: "123456-1234-1234-1234-1234567890",
                customer_id: "test_5"
              }
            end
          end

          it "returns an empty response" do
            result = webhook_service.call

            expect(result).to be_success
            expect(result.stripe_customer).to be_nil
          end
        end

        context "when customer in metadata exists" do
          let(:event_json) do
            get_stripe_fixtures("webhooks/customer_updated.json", version:) do |h|
              h["data"]["object"]["metadata"] = {
                lago_customer_id: customer.id,
                customer_id: "test_5"
              }
            end
          end

          context "when customer is linked to another stripe customer" do
            it "returns an empty result" do
              result = webhook_service.call

              expect(result).to be_success
              expect(result.stripe_customer).to be_nil
            end
          end

          context "when customer is not linked to another stripe customer" do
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
