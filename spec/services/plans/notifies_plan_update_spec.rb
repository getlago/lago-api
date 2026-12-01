# frozen_string_literal: true

require "rails_helper"

RSpec.describe Plans::NotifiesPlanUpdate do
  subject(:result) { service_class.call(plan:, notify_plan_update:) }

  let(:service_class) do
    Class.new(BaseService) do
      include Plans::NotifiesPlanUpdate

      const_set(:Result, BaseResult)

      notifies_plan_update(plan: -> { plan })

      def initialize(plan:, notify_plan_update:)
        @plan = plan
        @notify_plan_update = notify_plan_update
        super()
      end

      def call
        ActiveRecord::Base.transaction { notify_plan_update!(plan) }

        result
      end

      private

      attr_reader :plan, :notify_plan_update
    end
  end
  let(:plan) { parent_plan }
  let(:notify_plan_update) { true }
  let(:subscription) { create(:subscription, organization:, customer:, plan:) }
  let(:invoice) { create(:invoice, :draft, organization:, customer:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:) }
  let_it_be(:parent_plan) { create(:plan, organization:) }

  before do
    create(:invoice_subscription, organization:, invoice:, subscription:)
  end

  context "with a parent plan" do
    it "produces the activity log, flags the draft invoices and sends the webhook" do
      expect { result }.to change { invoice.reload.ready_to_be_refreshed }.from(false).to(true)

      expect(result).to be_success
      expect(Utils::ActivityLog).to have_produced("plan.updated").after_commit.with(plan)
      expect(SendWebhookJob).to have_been_enqueued.with("plan.updated", plan)
    end
  end

  context "with a child plan" do
    let(:plan) { create(:plan, organization:, parent_id: parent_plan.id) }

    it "flags the draft invoices and sends the webhook without an activity log" do
      expect { result }.to change { invoice.reload.ready_to_be_refreshed }.from(false).to(true)

      expect(result).to be_success
      expect(Utils::ActivityLog).not_to have_received(:produce)
      expect(SendWebhookJob).to have_been_enqueued.with("plan.updated", plan)
    end
  end

  context "when notify_plan_update is false" do
    let(:notify_plan_update) { false }

    it "emits nothing" do
      expect(result).to be_success
      expect(invoice.reload.ready_to_be_refreshed).to be(false)
      expect(Utils::ActivityLog).not_to have_received(:produce)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end

  context "when the plan is nil" do
    subject(:result) { service_class.call(plan: nil, notify_plan_update:) }

    it "emits nothing and does not raise" do
      expect(result).to be_success
      expect(invoice.reload.ready_to_be_refreshed).to be(false)
      expect(Utils::ActivityLog).not_to have_received(:produce)
      expect(SendWebhookJob).not_to have_been_enqueued
    end
  end
end
