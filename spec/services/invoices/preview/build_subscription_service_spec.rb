# frozen_string_literal: true

require "rails_helper"

RSpec.describe Invoices::Preview::BuildSubscriptionService do
  describe ".call" do
    subject(:result) { described_class.call(customer:, params:) }

    let(:subscriptions) { result.subscriptions }

    context "when customer is missing" do
      let(:customer) { nil }
      let(:params) { {} }

      it "fails with customer not found error" do
        expect(result).to be_failure
        expect(result.error.error_code).to eq("customer_not_found")
      end

      it "does not create any subscription" do
        expect { subject }.not_to change(Subscription, :count)
      end
    end

    context "when customer is present" do
      let(:customer) { create(:customer) }

      context "when plan matching code exists in the customer's organization" do
        let(:plan) { create(:plan, organization: customer.organization) }

        let(:params) do
          {
            plan_code: plan&.code,
            billing_time:,
            subscription_at: subscription_at&.iso8601
          }
        end

        before do
          create(:plan, organization: customer.organization, code: plan.code, parent: plan)
          plan.touch # rubocop:disable Rails/SkipsModelValidations
        end

        context "when valid billing time and subscribed at are provided" do
          let(:billing_time) { Subscription::BILLING_TIME.sample.to_s }
          let(:subscription_at) { generate(:past_date) }

          let(:expected_attributes) do
            {
              billing_time:,
              plan:,
              customer:,
              subscription_at: subscription_at.change(usec: 0),
              started_at: subscription_at.change(usec: 0)
            }
          end

          it "returns array containing new subscription with provided inputs" do
            expect(result).to be_success
            expect(subscriptions).to contain_exactly Subscription

            expect(subscriptions.first)
              .to be_new_record
              .and have_attributes(expected_attributes)
          end

          it "does not create any subscription" do
            expect { subject }.not_to change(Subscription, :count)
          end
        end

        context "when invalid or empty billing time and subscribed at are provided" do
          let(:billing_time) { "non-existing-time" }
          let(:subscription_at) { nil }

          let(:expected_attributes) do
            {
              billing_time: "calendar",
              plan:,
              customer:,
              subscription_at: Time.current,
              started_at: Time.current
            }
          end

          before { freeze_time }

          it "returns array containing new subscription with defaults" do
            expect(result).to be_success
            expect(subscriptions).to contain_exactly Subscription

            expect(subscriptions.first)
              .to be_new_record
              .and have_attributes(expected_attributes)
          end

          it "does not create any subscription" do
            expect { subject }.not_to change(Subscription, :count)
          end
        end
      end

      context "when plan matching code does not exist in the customer's organization" do
        let(:params) { {plan_code: create(:plan).code} }

        it "fails with plan not found error" do
          expect(result).to be_failure
          expect(result.error.error_code).to eq("plan_not_found")
        end

        it "does not create any subscription" do
          expect { subject }.not_to change(Subscription, :count)
        end
      end

      context "when a billing_entity is provided" do
        subject(:result) { described_class.call(customer:, params:, billing_entity:) }

        let(:plan) { create(:plan, organization: customer.organization) }
        let(:other_billing_entity) { create(:billing_entity, organization: customer.organization) }
        let(:params) { {plan_code: plan.code} }

        context "when the billing entity is resolved" do
          context "when the billing entity differs from the customer default" do
            let(:billing_entity) { other_billing_entity }

            it "assigns the billing entity on the subscription" do
              expect(result).to be_success
              expect(subscriptions.first.billing_entity_id).to eq(other_billing_entity.id)
            end
          end

          context "when the billing entity matches the customer default" do
            let(:billing_entity) { customer.billing_entity }

            it "leaves the subscription's billing_entity_id nil so it inherits at billing time" do
              expect(result).to be_success
              expect(subscriptions.first.billing_entity_id).to be_nil
            end
          end
        end
      end

      context "with connections" do
        let(:plan) { create(:plan, organization: customer.organization) }
        let(:params) { {plan_code: plan.code, connections:} }
        let(:connections) { {payment: {code: "gocardless_eu"}, crm: {behavior: "skip"}, accounting: {behavior: "inherit"}} }
        let(:gocardless) { create(:gocardless_customer, customer:, code: "gocardless_eu") }

        before do
          customer.organization.enable_feature_flag!(:multi_connection)
          create(:stripe_customer, customer:, code: "stripe_us", is_default: true)
          gocardless
        end

        it "builds the requested overrides on the new subscription without saving them" do
          expect { result }.not_to change(BillingObjectConnection, :count)

          expect(result).to be_success
          expect(subscriptions.first.billing_object_connections).to match_array([
            have_attributes(category: "payment", behavior: "specific", payment_provider_customer: gocardless, new_record?: true),
            have_attributes(category: "crm", behavior: "skip", integration_customer: nil, new_record?: true)
          ])
          expect(subscriptions.first.connection_snapshot).to include("payment" => gocardless, "crm" => nil)
        end

        context "when a connection code is unknown" do
          let(:connections) { {payment: {code: "unknown"}} }

          it "fails with a validation error" do
            expect(result).to be_failure
            expect(result.error.messages[:connections]).to eq(["connection_not_found"])
          end
        end

        context "when connections are malformed" do
          let(:connections) { {payment: {code: "gocardless_eu", behavior: "skip"}} }

          it "fails with a validation error" do
            expect(result).to be_failure
            expect(result.error.messages[:connections]).to eq(["invalid_connection_choice"])
          end
        end

        context "when the multi_connection flag is disabled" do
          before { customer.organization.disable_feature_flag!(:multi_connection) }

          it "returns a forbidden failure" do
            expect(result.error).to be_a(BaseService::ForbiddenFailure)
          end
        end
      end
    end
  end
end
