# frozen_string_literal: true

require "rails_helper"

RSpec.describe Orders::ExecuteService do
  subject(:execute_service) { described_class.new(order:) }

  let_it_be(:organization) { create_default(:organization, feature_flags: ["order_forms"]) }
  let_it_be(:customer) { create(:customer, organization:) }

  before_all do
    create_default(:plan)
  end

  let(:quote) { create(:quote, organization:, customer:, order_type:) }
  let(:quote_version) { create(:quote_version, :approved, quote:, organization:) }
  let(:order_form) { create(:order_form, :signed, organization:, customer:, quote_version:) }
  let(:order) { create(:order, organization:, customer:, order_form:, execution_mode: :order_only) }
  let(:order_type) { :one_off }

  describe "#call" do
    context "without premium license" do
      it "returns a forbidden failure" do
        result = execute_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("feature_unavailable")
      end
    end

    context "with premium license", :premium do
      context "when the order does not exist" do
        let(:order) { nil }

        it "returns a not found failure" do
          result = execute_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.resource).to eq("order")
        end
      end

      context "when the order_forms feature flag is disabled" do
        let(:customer) { create(:customer, organization:) }
        let(:organization) { create(:organization) }

        it "returns a forbidden failure" do
          result = execute_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ForbiddenFailure)
        end
      end

      context "when the organization is pending deletion" do
        let(:customer) { create(:customer, organization:) }
        let(:organization) { create(:organization, feature_flags: ["order_forms"], deletion_requested_at: Time.current) }

        it "leaves the order unexecuted" do
          result = execute_service.call

          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("organization_pending_deletion")
          expect(order.reload).to be_created
        end
      end

      context "when the organization is deactivated" do
        include_context "with self-serve enabled"

        let(:customer) { create(:customer, organization:) }
        let(:organization) { create(:organization, :deactivated, feature_flags: ["order_forms"]) }

        it "leaves the order unexecuted" do
          result = execute_service.call

          expect(result.error).to be_a(BaseService::ForbiddenFailure)
          expect(result.error.code).to eq("organization_deactivated")
          expect(order.reload).to be_created
        end
      end

      context "when the order is a one_off" do
        it "delegates to the one_off execute service" do
          allow(Orders::OneOff::ExecuteService).to receive(:call).and_call_original

          execute_service.call

          expect(Orders::OneOff::ExecuteService).to have_received(:call).with(order:)
        end
      end

      context "when the order is a subscription_creation" do
        let(:order_type) { :subscription_creation }

        it "delegates to the subscription_creation execute service" do
          allow(Orders::SubscriptionCreation::ExecuteService).to receive(:call).and_call_original

          execute_service.call

          expect(Orders::SubscriptionCreation::ExecuteService).to have_received(:call).with(order:)
        end
      end

      context "when the order is a subscription_amendment" do
        let(:order_type) { :subscription_amendment }
        let(:quote) do
          create(
            :quote,
            organization:,
            customer:,
            order_type:,
            subscription: create(:subscription, organization:, customer:)
          )
        end

        it "delegates to the subscription_amendment execute service" do
          allow(Orders::SubscriptionAmendment::ExecuteService).to receive(:call).and_call_original

          execute_service.call

          expect(Orders::SubscriptionAmendment::ExecuteService).to have_received(:call).with(order:)
        end
      end

      context "when the order type has no execute service" do
        before { allow(order).to receive(:order_type).and_return("scheduled_amendment") }

        it "returns a validation failure" do
          result = execute_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:order_type]).to include("unsupported_order_type")
        end
      end
    end
  end
end
