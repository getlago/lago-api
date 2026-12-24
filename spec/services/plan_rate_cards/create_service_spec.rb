# frozen_string_literal: true

require "rails_helper"

RSpec.describe PlanRateCards::CreateService do
  subject(:result) { described_class.call(catalog_plan:, params:) }

  let_it_be(:organization) { create(:organization) }

  before_all do
    create_default(:billable_metric)
  end

  let_it_be(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:rate_card) { create(:rate_card, organization:) }

  let(:params) { {rate_card_code: rate_card.code, units: "10"} }

  let(:activity_log_calls) { [] }

  before do
    allow(Utils::ActivityLog).to receive(:produce) do |*args, **kwargs, &block|
      activity_log_calls << {args:, kwargs:, block:}
    end
  end

  it "creates a plan product" do
    expect { result }.to change(PlanRateCard, :count).by(1)

    plan_rate_card = result.plan_rate_card
    expect(plan_rate_card.catalog_plan).to eq(catalog_plan)
    expect(plan_rate_card.rate_card).to eq(rate_card)
    expect(plan_rate_card.units).to eq(10)
  end

  it "creates a default rate phase" do
    expect { result }.to change(RatePhase, :count).by(1)

    rate_phase = result.plan_rate_card.rate_phases.first
    expect(rate_phase.position).to eq(1)
    expect(rate_phase.billing_interval_cycle_count).to be_nil
    expect(rate_phase.contract_rate_card_id).to be_nil
  end

  context "with a billing scope" do
    let(:params) { super().merge(billing_scope: "segment") }

    it "stores the scope and supplied units" do
      expect(result).to be_success
      expect(result.plan_rate_card.reload).to have_attributes(billing_scope: "segment", units: 10)
    end
  end

  context "with an invalid billing scope" do
    let(:params) { super().merge(billing_scope: "unknown") }

    it "rejects the scope without creating a card or phases" do
      expect { result }.to not_change(PlanRateCard, :count).and not_change(RatePhase, :count)
      expect(result.error.messages[:billing_scope]).to eq(["value_is_invalid"])
    end
  end

  context "with a null billing scope" do
    let(:params) { super().merge(billing_scope: nil) }

    it "uses cycle billing" do
      expect(result).to be_success
      expect(result.plan_rate_card.reload.billing_scope).to eq("cycle")
    end
  end

  it "publishes one plan_rate_card.created pair after creating its phase" do
    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with do |*args|
      expect(args).to eq(["plan_rate_card.created", result.plan_rate_card])
    end

    card = result.plan_rate_card
    expect(Utils::ActivityLog).to have_received(:produce).with(
      card,
      "plan_rate_card.created",
      after_commit: true
    )
    activity_call = activity_log_calls.find { |call| call[:args] == [card, "plan_rate_card.created"] }
    expect(activity_call.fetch(:block)).to be_a(Proc)
    expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, "plan_rate_card.updated", any_args)
  end

  context "when the plan already prices the whole item" do
    before { create(:plan_rate_card, organization:, catalog_plan:, rate_card: create(:rate_card, organization:, product: rate_card.product)) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:rate_card]).to eq(["product_already_priced"])
    end
  end

  context "when the plan already prices the same filter slice" do
    let(:product) { create(:product, organization:) }
    let(:filter) { create(:product_filter, organization:, product:) }
    let(:rate_card) { create(:rate_card, organization:, product:, product_filter: filter) }

    before { create(:plan_rate_card, organization:, catalog_plan:, rate_card: create(:rate_card, organization:, product:, product_filter: filter)) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:rate_card]).to eq(["product_filter_already_priced"])
    end
  end

  context "when the plan prices a different slice of the same item" do
    before do
      filter = create(:product_filter, organization:, product: rate_card.product)
      scoped_card = create(:rate_card, organization:, product: rate_card.product, product_filter: filter)
      create(:plan_rate_card, organization:, catalog_plan:, rate_card: scoped_card)
    end

    it "creates the entry" do
      expect(result).to be_success
    end
  end

  context "when the rate card currency does not match the plan currency" do
    let(:rate_card) { create(:rate_card, organization:, currency: "USD") }

    it "rejects the attachment at configuration time" do
      expect { result }.not_to change(PlanRateCard, :count)

      expect(result).not_to be_success
      expect(result.error.messages[:currency]).to eq(["currency_does_not_match"])
    end
  end

  context "with a nested rate_phases sequence" do
    let(:params) do
      {
        rate_card_code: rate_card.code,
        units: "1",
        rate_phases: [
          {code: "launch", position: 1, name: "Launch", billing_interval_cycle_count: 3},
          {code: "standard", position: 2, name: "Standard", billing_interval_cycle_count: nil}
        ]
      }
    end

    it "creates the entry with the provided phases instead of the default" do
      expect(result).to be_success
      expect(result.plan_rate_card.rate_phases.order(:position).pluck(:name)).to eq(%w[Launch Standard])
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, "plan_rate_card.updated", any_args)
    end

    it "emits only the owning card pair for nested phase creation" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).exactly(1).times
      expect(Utils::ActivityLog).to have_received(:produce).with(
        result.plan_rate_card,
        "plan_rate_card.created",
        after_commit: true
      )
      expect(Utils::ActivityLog).not_to have_received(:produce).with(anything, "plan_rate_card.updated", any_args)
    end
  end

  context "with an invalid nested rate_phases sequence" do
    let(:params) do
      {
        rate_card_code: rate_card.code,
        rate_phases: [
          {code: "launch", position: 1, billing_interval_cycle_count: 3},
          {code: "standard", position: 3, billing_interval_cycle_count: nil}
        ]
      }
    end

    it "fails and rolls the whole create back" do
      existing_count = PlanRateCard.count
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(PlanRateCard.count).to eq(existing_count)
      expect(result).not_to be_success
      expect(result.error.messages[:rate_phases]).to eq(["positions_must_be_contiguous"])
      expect(activity_log_calls).to be_empty
    end
  end

  context "with an explicit empty rate_phases list" do
    let(:params) { {rate_card_code: rate_card.code, rate_phases: []} }

    it "rejects it instead of silently creating the default phase" do
      expect { result }.not_to change(PlanRateCard, :count)
      expect(result).not_to be_success
      expect(result.error.messages[:rate_phases]).to eq(["value_is_mandatory"])
    end
  end

  context "when the plan is missing" do
    let(:catalog_plan) { nil }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end

  context "when the rate card does not exist" do
    let(:params) { {rate_card_code: "unknown"} }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("rate_card")
    end
  end

  context "when the plan's contracts don't follow it" do
    let(:contract) { create(:contract, catalog_plan:, organization:, sync_from_plan: false) }

    before { contract }

    it "adds the rate card to the plan only" do
      expect(result).to be_success
      expect(contract.applied_rate_cards).to be_empty
    end
  end

  context "when the plan has contracts" do
    before { create(:contract, catalog_plan:, organization:) }

    it "forbids adding a rate card" do
      expect(result).not_to be_success
      expect(result.error.messages[:plan]).to eq(["plan_locked"])
    end
  end

  context "when the plan's only contract was canceled" do
    before { create(:contract, :canceled, catalog_plan:, organization:, customer: create(:customer, organization:)) }

    it "adds the rate card" do
      expect(result).to be_success
      expect(catalog_plan.applied_rate_cards).to eq([result.plan_rate_card])
    end
  end
end
