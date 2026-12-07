# frozen_string_literal: true

require "rails_helper"

RSpec.describe RatePhases::CreateService do
  subject(:result) { described_class.call(plan_rate_card:, params:) }

  let_it_be(:organization) { create(:organization) }
  let(:plan_rate_card) { create(:plan_rate_card, organization:) }
  let(:terminal_position) { 1 }
  let!(:terminal) { create(:rate_phase, plan_rate_card:, organization:, position: terminal_position, billing_interval_cycle_count: nil) }
  let(:params) { {code: "trial", position: 1, billing_interval_cycle_count: 6, name: "Trial period"} }

  before {
    allow(Utils::ActivityLog).to receive(:produce_after_commit).and_yield
    create_default(:billable_metric)
  }

  def activity_payload(owner, event_type)
    expect(kafka_messages.size).to eq(1)
    payload = JSON.parse(kafka_messages.first.fetch(:payload))
    expect(payload).to include(
      "activity_type" => event_type,
      "resource_id" => owner.id,
      "resource_type" => owner.class.name
    )
    payload
  end

  it "creates a rate phase" do
    expect { result }.to change(RatePhase, :count).by(1)

    rate_phase = result.rate_phase
    expect(rate_phase.plan_rate_card).to eq(plan_rate_card)
    expect(rate_phase.organization).to eq(organization)
    expect(rate_phase.position).to eq(1)
    expect(rate_phase.billing_interval_cycle_count).to eq(6)
    expect(rate_phase.name).to eq("Trial period")
    expect(rate_phase.code).to eq("trial")
  end

  it "publishes one owning plan_rate_card.updated pair with the hierarchy diff" do
    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("plan_rate_card.updated", plan_rate_card)

    expect(Utils::ActivityLog).to have_received(:produce_after_commit).with(
      plan_rate_card,
      "plan_rate_card.updated"
    )
  end

  it "locks the parent entry while renumbering" do
    allow(plan_rate_card).to receive(:with_lock).and_call_original

    result

    expect(plan_rate_card).to have_received(:with_lock)
  end

  context "with a priced metered advance contract rate card" do
    subject(:result) { described_class.call(contract_rate_card:, params:) }

    let(:params) { super().merge(billing_interval_cycle_count: nil) }

    let(:customer) { create(:customer, organization:) }
    let(:contract) { create(:contract, :pending, organization:, customer:) }
    let(:rate_card) { create(:rate_card, :advance, organization:) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: contract.started_at.beginning_of_day)
    end

    it "creates the phase for the metered advance card" do
      expect(result).to be_success
      expect(result.rate_phase).to be_persisted
    end
  end

  context "when the code is missing" do
    before { params.delete(:code) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:code]).to be_present
    end
  end

  context "when inserting between existing phases" do
    let(:terminal_position) { 2 }
    let!(:launch) { create(:rate_phase, plan_rate_card:, organization:, position: 1, billing_interval_cycle_count: 3) }

    let(:params) { {code: "ramp", position: 2, billing_interval_cycle_count: 6, name: "Ramp"} }

    it "shifts the later phases down" do
      expect(result).to be_success
      expect(result.rate_phase.position).to eq(2)
      expect(launch.reload.position).to eq(1)
      expect(terminal.reload.position).to eq(3)
    end
  end

  context "when the override's pricing unit conversion rate is not a number" do
    let(:plan_rate_card) do
      create(:plan_rate_card, organization:, rate_card: create(:rate_card, organization:, applied_pricing_unit_code: "credits"))
    end
    let(:params) do
      super().merge(rate_override: {rate_model: "standard", rate_properties: {"amount" => "2"}, pricing_unit_conversion_rate: "abc"})
    end

    it "fails without creating a phase or an override, and keeps the positions" do
      expect { result }.to not_change(RatePhase, :count).and not_change(RateOverride, :count)

      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq({pricing_unit_conversion_rate: ["value_is_invalid"]})
      expect(terminal.reload.position).to eq(1)
    end
  end

  context "when the new phase would end the timeline" do
    let!(:terminal) { nil }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:billing_interval_cycle_count]).to eq(["last_phase_must_be_indefinite"])
    end
  end

  context "when position is omitted" do
    let!(:terminal) { create(:rate_phase, plan_rate_card:, organization:, position: 1, billing_interval_cycle_count: nil) }

    let(:params) { {code: "intro", billing_interval_cycle_count: 3} }

    it "inserts a definite phase before the indefinite tail" do
      expect(result).to be_success
      expect(result.rate_phase.position).to eq(1)
      expect(terminal.reload.position).to eq(2)
    end

    context "when the new phase is indefinite" do
      let(:params) { {billing_interval_cycle_count: nil} }

      it "rejects a second indefinite phase" do
        expect(result).not_to be_success
        expect(result.error.messages[:billing_interval_cycle_count]).to eq(["indefinite_phase_must_be_last"])
      end
    end
  end

  context "when the position is not an integer" do
    let(:params) { {code: "trial", position: true, billing_interval_cycle_count: 3} }

    it "returns a validation failure" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(result).not_to be_success
      expect(result.error.messages[:position]).to eq(["positions_must_be_contiguous"])
      expect(Utils::ActivityLog).not_to have_received(:produce_after_commit).with(anything, "plan_rate_card.updated", any_args)
    end
  end

  context "when the position is out of range" do
    let(:params) { {position: 3, billing_interval_cycle_count: 3} }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:position]).to eq(["positions_must_be_contiguous"])
    end
  end

  context "when inserting an indefinite phase before the end" do
    let(:terminal_position) { 2 }
    let(:params) { {position: 1, billing_interval_cycle_count: nil} }

    before { create(:rate_phase, plan_rate_card:, organization:, position: 1, billing_interval_cycle_count: 3) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:billing_interval_cycle_count]).to eq(["indefinite_phase_must_be_last"])
    end

    context "when the cycle count is an empty string" do
      let(:params) { {code: "sneaky", position: 1, billing_interval_cycle_count: ""} }

      it "treats it as indefinite and rejects it too" do
        expect(result).not_to be_success
        expect(result.error.messages[:billing_interval_cycle_count]).to eq(["indefinite_phase_must_be_last"])
      end
    end
  end

  context "when the plan has contracts" do
    before { create(:contract, catalog_plan: plan_rate_card.catalog_plan, organization: plan_rate_card.organization) }

    it "returns a validation failure" do
      expect(result).not_to be_success
      expect(result.error.messages[:rate_phase]).to eq(["plan_locked"])
    end
  end

  context "when the plan's only contract was canceled" do
    before do
      organization = plan_rate_card.organization
      create(:contract, :canceled, catalog_plan: plan_rate_card.catalog_plan, organization:, customer: create(:customer, organization:))
    end

    it "creates the phase" do
      expect(result).to be_success
    end
  end

  context "when no parent is provided" do
    subject(:result) { described_class.call(params:) }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::NotFoundFailure)
    end
  end

  context "when the phase belongs to a contract rate card" do
    subject(:result) { described_class.call(contract_rate_card:, params:) }

    let(:contract) { create(:contract, :pending, organization:, customer: create(:customer, organization:)) }
    let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:) }
    let!(:terminal) do
      create(:rate_phase, :contract_level, contract_rate_card:, organization:, position: 1, billing_interval_cycle_count: nil)
    end

    it "publishes one contract_rate_card.updated pair" do
      expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with("contract_rate_card.updated", contract_rate_card)

      expect(Utils::ActivityLog).to have_received(:produce_after_commit).with(
        contract_rate_card,
        "contract_rate_card.updated"
      )
    end
  end

  context "when logging a phase insertion", :capture_kafka_messages, transaction: false do
    let(:organization) { create(:organization) }
    let!(:terminal) { create(:rate_phase, plan_rate_card:, organization:, code: "forever", position: 2, billing_interval_cycle_count: nil) }
    let!(:intro) { create(:rate_phase, plan_rate_card:, organization:, code: "intro", position: 1, billing_interval_cycle_count: 3) }
    let(:params) { {code: "trial", name: "Trial", position: 1, billing_interval_cycle_count: 1} }

    before do
      allow(Utils::ActivityLog).to receive(:available?).and_return(true)
      allow(Utils::ActivityLog).to receive(:produce_after_commit).and_call_original
    end

    it "emits one owner update with the ordered phase changes" do
      expect(result).to be_success
      payload = activity_payload(plan_rate_card, "plan_rate_card.updated")
      before_phases, after_phases = payload.fetch("activity_object_changes").fetch("rate_phases")
      expect([before_phases.map { |phase| phase.fetch("code") }, after_phases.map { |phase| phase.fetch("code") }])
        .to eq([%w[intro forever], %w[trial intro forever]])
      expect(payload.fetch("activity_object_changes")).not_to have_key("rate_phases_count")
      expect(intro.reload.position).to eq(2)
    end
  end
end
