# frozen_string_literal: true

require "rails_helper"

RSpec.describe PaymentMethods::SetAsDefaultService do
  subject(:default_service) { described_class.new(payment_method:) }

  let(:required_permission) { "payment_methods:update" }
  let(:customer) { create(:customer, organization:) }
  let(:user) { membership.user }
  let(:payment_method) { create(:payment_method, customer:, organization:, is_default: false) }
  let(:payment_method2) { create(:payment_method, customer:, organization:, is_default: true) }
  let(:payment_method3) { create(:payment_method, customer:, organization:, is_default: false) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }

  describe "#call" do
    context "when payment method exists" do
      before do
        payment_method
        payment_method2
        payment_method3
      end

      it "serializes under a per-customer advisory lock" do
        allow(Customers::LockService).to receive(:call).and_call_original

        default_service.call

        expect(Customers::LockService).to have_received(:call).with(customer:, scope: :payment_method)
      end

      it "correctly sets default payment method" do
        default_service.call

        expect(payment_method.reload.is_default).to eq(true)
        expect(payment_method2.reload.is_default).to eq(false)
        expect(payment_method3.reload.is_default).to eq(false)
      end

      it "touches the updated_at of the demoted payment methods" do
        expect { default_service.call }.to change { payment_method2.reload.updated_at }
      end

      context "when the customer's payment methods belong to several connections", skip: "Needs the unique_default_payment_method_per_customer index dropped, so each connection keeps its own default." do
        let(:payment_provider_customer) { create(:stripe_customer, customer:, organization:) }
        let(:other_payment_provider_customer) { create(:stripe_customer, customer:, organization:) }
        let(:payment_method) { create(:payment_method, payment_provider_customer:, is_default: false) }
        let(:payment_method2) { create(:payment_method, payment_provider_customer:, provider_method_id: "ext_456", is_default: true) }
        let(:payment_method3) { create(:payment_method, payment_provider_customer: other_payment_provider_customer, is_default: true) }

        it "keeps a single default for the customer" do
          default_service.call

          expect(payment_method.reload.is_default).to eq(true)
          expect(payment_method2.reload.is_default).to eq(false)
          expect(payment_method3.reload.is_default).to eq(false)
        end

        context "with multi_connection" do
          let(:organization) { create(:organization, feature_flags: ["multi_connection"]) }

          it "sets the default within the payment method's connection only" do
            default_service.call

            expect(payment_method.reload.is_default).to eq(true)
            expect(payment_method2.reload.is_default).to eq(false)
            expect(payment_method3.reload.is_default).to eq(true)
          end

          it "does not touch the payment methods of other connections" do
            expect { default_service.call }.not_to change { payment_method3.reload.updated_at }
          end

          context "when the payment method has no connection" do
            let(:payment_method) { create(:payment_method, payment_provider_customer: nil, customer:, organization:, is_default: false) }
            let(:payment_method2) { create(:payment_method, payment_provider_customer: nil, customer:, organization:, is_default: true) }

            it "sets the default among the payment methods without a connection" do
              default_service.call

              expect(payment_method.reload.is_default).to eq(true)
              expect(payment_method2.reload.is_default).to eq(false)
              expect(payment_method3.reload.is_default).to eq(true)
            end
          end
        end
      end

      context "when the advisory lock cannot be acquired" do
        before do
          allow(Customers::LockService).to receive(:call)
            .and_raise(BaseLockService::FailedToAcquireLock, "Failed to acquire lock customer-#{customer.id}-payment_method")
        end

        it "returns a lock acquisition failure that wraps the original exception" do
          result = default_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::LockAcquisitionFailure)
          expect(result.error.code).to eq("lock_acquisition_failed")
          expect(result.error.original_error).to be_a(BaseLockService::FailedToAcquireLock)
        end

        it "does not change the default payment method" do
          default_service.call

          expect(payment_method.reload.is_default).to eq(false)
          expect(payment_method2.reload.is_default).to eq(true)
        end
      end
    end

    context "when the payment method is a shared payment token row" do
      let(:payment_method) { create(:payment_method, customer:, organization:, is_default: false, provider_method_type: "shared_payment_token", provider_method_id: "spt_123", details: {}) }

      it "refuses to make it the default" do
        result = default_service.call

        expect(result).not_to be_success
        expect(result.error.code).to eq("single_use_payment_method")
        expect(payment_method.reload.is_default).to eq(false)
      end
    end

    context "when billing entity is nil" do
      let(:payment_method) { nil }

      it "returns a not found failure" do
        result = default_service.call
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.message).to eq("payment_method_not_found")
      end
    end
  end
end
