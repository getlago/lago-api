# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentProviderCustomers::DestroyService do
  subject(:destroy_service) { described_class.new(payment_provider_customer:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }

  let(:payment_provider_customer) do
    create(:stripe_customer, organization:, customer:, is_default: true)
  end

  before { payment_provider_customer }

  describe "#call" do
    subject(:result) { destroy_service.call }

    context "when payment provider customer is not found" do
      let(:payment_provider_customer) { nil }

      it "returns an error" do
        expect(result).not_to be_success
        expect(result.error.error_code).to eq("payment_provider_customer_not_found")
      end
    end

    context "with a payment provider customer" do
      it "sets the payment provider customer as NOT default" do
        expect { destroy_service.call }
          .to change { payment_provider_customer.reload.is_default }
          .from(true)
          .to(false)
      end

      it "does not flag another connection of the customer as default" do
        other_connection = create(:gocardless_customer, organization:, customer:, is_default: false)

        expect { destroy_service.call }.not_to change { other_connection.reload.is_default }.from(false)
        expect(customer.default_connection("payment")).to be_nil
      end

      it "soft deletes the payment provider customer" do
        freeze_time do
          expect { destroy_service.call }
            .to change { payment_provider_customer.reload.deleted_at }.from(nil).to(Time.current)
        end
      end

      it "returns the payment provider customer" do
        expect(result).to be_success
        expect(result.payment_provider_customer).to eq(payment_provider_customer)
      end

      context "with associated payment methods" do
        let(:payment_method) do
          create(:payment_method, organization:, customer:, payment_provider_customer:)
        end

        before { payment_method }

        it "soft deletes the associated payment methods" do
          expect { destroy_service.call }
            .to change { payment_method.reload.deleted_at }.from(nil)
        end
      end

      context "when the connection is the customer's active provider" do
        let(:customer) do
          create(:customer, organization:, payment_provider: "stripe", payment_provider_code: "stripe_1")
        end

        it "clears the customer's payment provider and code" do
          destroy_service.call

          expect(customer.reload.payment_provider).to be_nil
          expect(customer.payment_provider_code).to be_nil
        end
      end

      context "when the connection is not the customer's active provider" do
        let(:customer) do
          create(:customer, organization:, payment_provider: "gocardless", payment_provider_code: "gc_1")
        end

        it "leaves the customer's payment provider untouched" do
          destroy_service.call

          expect(customer.reload.payment_provider).to eq("gocardless")
          expect(customer.payment_provider_code).to eq("gc_1")
        end
      end
    end

    context "when billing objects route to the connection" do
      let(:subscription) { create(:subscription, customer:, organization:) }

      before do
        create(:billing_object_connection, owner: subscription, organization:,
          category: "payment", behavior: "specific", payment_provider_customer:)
      end

      it "removes the override rows" do
        expect { result }.to change(BillingObjectConnection, :count).by(-1)
      end

      it "lets the object fall back to the customer default instead of resolving to nothing" do
        result

        fallback = create(:gocardless_customer, customer:, organization:, is_default: true)

        expect(subscription.reload.effective_payment_connection).to eq(fallback)
      end
    end
  end
end
