# frozen_string_literal: true

require "rails_helper"

RSpec.describe Subscriptions::ActivationRules::Payment::SatisfyForZeroAmountService do
  subject(:result) { described_class.call(subscription:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:plan) { create(:plan, organization:, pay_in_advance: true) }
  let(:subscription) { create(:subscription, :incomplete, organization:, customer:, plan:) }

  context "when the payment rule is pending" do
    let(:rule) { create(:payment_subscription_activation_rule, subscription:, status: "pending") }

    before { rule }

    it "satisfies the rule and activates the subscription" do
      expect(result).to be_success
      expect(result.subscription).to eq(subscription)
      expect(rule.reload).to be_satisfied
      expect(subscription.reload).to be_active
    end

    context "when the rule evaluation fails" do
      let(:failed_result) do
        Subscriptions::ActivationRules::Payment::EvaluateService::Result.new.service_failure!(code: "boom", message: "boom")
      end

      before do
        allow(Subscriptions::ActivationRules::Payment::EvaluateService).to receive(:call).and_return(failed_result)
      end

      it "raises the failure" do
        expect { result }.to raise_error(BaseService::ServiceFailure)
      end
    end

    context "when the status resolution fails" do
      let(:failed_result) do
        Subscriptions::ActivationRules::ResolveSubscriptionStatusService::Result.new.service_failure!(code: "boom", message: "boom")
      end

      before do
        allow(Subscriptions::ActivationRules::ResolveSubscriptionStatusService).to receive(:call).and_return(failed_result)
      end

      it "raises the failure" do
        expect { result }.to raise_error(BaseService::ServiceFailure)
      end
    end
  end

  context "when the subscription has no payment rule" do
    it "raises a not found error" do
      expect { result }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end
end
