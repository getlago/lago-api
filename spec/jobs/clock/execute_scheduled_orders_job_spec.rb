# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clock::ExecuteScheduledOrdersJob, job: true do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }

  let!(:due_order) { create(:order, organization:, customer:, execution_mode: :execute_in_lago, execute_at: 1.hour.ago) }
  let!(:future_order) { create(:order, organization:, customer:, execution_mode: :execute_in_lago, execute_at: 1.hour.from_now) }
  let!(:executed_order) { create(:order, :executed_in_lago, organization:, customer:, execute_at: 1.hour.ago) }
  let!(:failed_order) { create(:order, :failed, organization:, customer:, execute_at: 1.hour.ago) }

  describe ".perform" do
    it "enqueues ExecuteOrderJob only for due, created orders" do
      described_class.perform_now

      expect(Orders::ExecuteOrderJob).to have_been_enqueued.with(due_order)
      expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(future_order)
      expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(executed_order)
      expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(failed_order)
    end

    context "with a due order of an organization pending deletion" do
      let(:closed_organization) { create(:organization, deletion_requested_at: Time.current) }
      let(:closed_order) do
        create(:order, organization: closed_organization, customer: create(:customer, organization: closed_organization),
          execution_mode: :execute_in_lago, execute_at: 1.hour.ago)
      end

      before { closed_order }

      it "executes the orders of the other organizations only" do
        described_class.perform_now

        expect(Orders::ExecuteOrderJob).to have_been_enqueued.with(due_order)
        expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(closed_order)
      end
    end

    context "with a due order of a deactivated organization" do
      include_context "with self-serve enabled"

      let(:paused_organization) { create(:organization, :deactivated) }
      let(:paused_order) do
        create(:order, organization: paused_organization, customer: create(:customer, organization: paused_organization),
          execution_mode: :execute_in_lago, execute_at: 1.hour.ago)
      end

      before { paused_order }

      it "executes the orders of the other organizations only" do
        described_class.perform_now

        expect(Orders::ExecuteOrderJob).to have_been_enqueued.with(due_order)
        expect(Orders::ExecuteOrderJob).not_to have_been_enqueued.with(paused_order)
      end
    end
  end
end
