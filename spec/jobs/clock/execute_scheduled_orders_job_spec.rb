# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::ExecuteScheduledOrdersJob, job: true do
  let(:organization) { create(:organization, feature_flags: ["order_forms"]) }
  let(:customer) { create(:customer, organization:) }

  let!(:due_order) { create(:order, organization:, customer:, execution_mode: :execute_in_lago, execute_at: 1.hour.ago) }
  let!(:future_order) { create(:order, organization:, customer:, execution_mode: :execute_in_lago, execute_at: 1.hour.from_now) }
  let!(:executed_order) { create(:order, :executed_in_lago, organization:, customer:, execute_at: 1.hour.ago) }
  let!(:failed_order) { create(:order, :failed, organization:, customer:, execute_at: 1.hour.ago) }

  describe ".perform" do
    it "enqueues ExecuteOrderJob only for due, created orders", :premium do
      described_class.perform_now

      expect(Orders::ExecuteOrderJob).to have_been_enqueued.with(due_order)
      expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(future_order)
      expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(executed_order)
      expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(failed_order)
    end

    context "when the organization does not have the order_forms feature flag", :premium do
      let(:organization) { create(:organization, feature_flags: []) }

      it "does not enqueue ExecuteOrderJob and leaves the order created" do
        described_class.perform_now

        expect(Orders::ExecuteOrderJob).not_to have_been_enqueued
        expect(due_order.reload).to be_created
      end
    end

    context "without a premium license" do
      it "does not enqueue ExecuteOrderJob and leaves the order created" do
        described_class.perform_now

        expect(Orders::ExecuteOrderJob).not_to have_been_enqueued
        expect(due_order.reload).to be_created
      end
    end

    context "with an enabled and a disabled organization", :premium do
      let(:disabled_organization) { create(:organization, feature_flags: []) }
      let(:disabled_customer) { create(:customer, organization: disabled_organization) }
      let(:disabled_order) do
        create(:order, organization: disabled_organization, customer: disabled_customer, execution_mode: :execute_in_lago, execute_at: 1.hour.ago)
      end

      before { disabled_order }

      it "enqueues ExecuteOrderJob only for the enabled organization" do
        described_class.perform_now

        expect(Orders::ExecuteOrderJob).to have_been_enqueued.with(due_order)
        expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(disabled_order)
      end
    end
  end
end
