# frozen_string_literal: true

require "rails_helper"

RSpec.describe PlanRateCards::DestroyService, :capture_kafka_messages do
  subject(:result) { described_class.call(plan_rate_card:) }

  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:) }

  before do
    create_default(:billable_metric)
  end

  it "soft deletes the entry" do
    expect(result).to be_success
    expect(result.plan_rate_card).to be_discarded
    expect(catalog_plan.reload.applied_rate_cards).to be_empty
  end

  context "when another instance has already destroyed the entry" do
    subject(:result) { described_class.call(plan_rate_card: stale_plan_rate_card) }

    let(:stale_plan_rate_card) { PlanRateCard.find(plan_rate_card.id) }

    before do
      allow(Utils::ActivityLog).to receive(:available?).and_return(true)
      stale_plan_rate_card
      described_class.call(plan_rate_card:)
    end

    it "returns not found without publishing another event pair", :capture_kafka_messages do
      expect do
        expect(result).not_to be_success
      end.not_to have_enqueued_job(SendWebhookJob)

      expect(result.error.resource).to eq("applied_rate_card")
      expect(kafka_messages.count { |message| JSON.parse(message.fetch(:payload)).fetch("activity_type") == "plan_rate_card.deleted" }).to eq(1)
    end
  end

  it "discards the entry's phases and their overrides" do
    rate_override = create(:rate_override, organization:)
    phase = create(:rate_phase, organization:, plan_rate_card:, position: 1, rate_override:)

    result

    expect(phase.reload).to be_discarded
    expect(rate_override.reload).to be_discarded
  end

  it "publishes one legacy plan_rate_card.deleted pair without a snapshot" do
    override = create(:rate_override, organization:)
    phase = create(:rate_phase, organization:, plan_rate_card:, position: 1, rate_override: override)
    allow(Utils::ActivityLog).to receive(:available?).and_return(true)

    expect { result }.to have_enqueued_job_after_commit(SendWebhookJob).with(
      "plan_rate_card.deleted",
      plan_rate_card
    )
    activity = JSON.parse(kafka_messages.sole.fetch(:payload))
    expect(activity).to include(
      "activity_type" => "plan_rate_card.deleted",
      "resource_type" => "PlanRateCard",
      "resource_id" => plan_rate_card.id
    )
    expect(activity.fetch("activity_object")).to include("lago_id" => plan_rate_card.id)
    expect(activity.fetch("activity_object")).not_to have_key("rate_phases_count")
    expect(activity.fetch("activity_object")).not_to have_key("rate_phases")
    expect(phase.reload).to be_discarded
    expect(override.reload).to be_discarded
    expect(plan_rate_card.reload.rate_phases).to be_empty
    serialized_card = ::V2::PlanRateCardSerializer.new(plan_rate_card, root_name: "plan_rate_card").serialize
    expect(serialized_card).not_to have_key(:rate_phases_count)
    expect(serialized_card).not_to have_key(:rate_phases)
  end

  it "supports suppressing the card event pair for a caller-owned cascade" do
    override = create(:rate_override, organization:)
    phase = create(:rate_phase, organization:, plan_rate_card:, position: 1, rate_override: override)
    allow(Utils::ActivityLog).to receive(:available?).and_return(true)

    expect do
      described_class.call(plan_rate_card:, emit_events: false)
    end.not_to have_enqueued_job(SendWebhookJob)
    expect(kafka_messages).to be_empty
    expect(phase.reload).to be_discarded
    expect(override.reload).to be_discarded
  end

  context "when the surrounding transaction rolls back" do
    before do
      allow(Utils::ActivityLog).to receive(:available?).and_return(true)
    end

    it "does not deliver the deletion pair", transaction: false do
      plan_rate_card
      expect do
        ActiveRecord::Base.transaction do
          result
          raise ActiveRecord::Rollback
        end
      end.not_to have_enqueued_job(SendWebhookJob)

      expect(kafka_messages).to be_empty
      expect(plan_rate_card.reload).not_to be_discarded
    end
  end

  context "when the plan's contracts don't follow it" do
    before { create(:contract, catalog_plan:, organization:, sync_from_plan: false) }

    it "removes the rate card" do
      expect(result).to be_success
      expect(plan_rate_card.reload).to be_discarded
    end
  end

  context "when the plan has contracts" do
    before { create(:contract, catalog_plan:, organization:) }

    it "forbids the deletion" do
      expect(result).not_to be_success
      expect(result.error.messages[:plan]).to eq(["plan_locked"])
      expect(plan_rate_card.reload).not_to be_discarded
      expect(kafka_messages).to be_empty
    end
  end

  context "when the plan's only contract was canceled" do
    before { create(:contract, :canceled, catalog_plan:, organization:, customer: create(:customer, organization:)) }

    it "deletes the entry" do
      expect(result).to be_success
      expect(plan_rate_card.reload).to be_discarded
    end
  end

  context "when a plan credit allocation names the card's slice" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:phase) { create(:rate_phase, organization:, plan_rate_card:, position: 1) }
    let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:) }
    let(:allocation) do
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product: plan_rate_card.rate_card.product)
    end

    before do
      allow(Utils::ActivityLog).to receive(:available?).and_return(true)
      phase
      allocation
    end

    it "fails with an attached_to_credit_allocations error and keeps the card" do
      expect { result }.not_to have_enqueued_job(SendWebhookJob)
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(rate_card: ["attached_to_credit_allocations"])
      expect(plan_rate_card.reload).not_to be_discarded
      expect(phase.reload).not_to be_discarded
      expect(kafka_messages).to be_empty
    end

    context "with a contract on the plan" do
      before { create(:contract, catalog_plan:, organization:) }

      it "forbids the deletion on the plan" do
        expect(result).not_to be_success
        expect(result.error.messages).to eq({plan: ["plan_locked"]})
        expect(plan_rate_card.reload).not_to be_discarded
        expect(kafka_messages).to be_empty
      end
    end

    context "when the caller turns the check off" do
      subject(:result) { described_class.call(plan_rate_card:, check_credit_allocations: false) }

      it "discards the card without reading the credit allocations" do
        statements = capture_sql { result }

        expect(result).to be_success
        expect(plan_rate_card.reload).to be_discarded
        expect(statements).not_to include(a_string_matching(/FROM "plan_wallet_credit_allocations"/))
      end
    end

    context "when the credit allocation is deleted" do
      let(:allocation) do
        create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product: plan_rate_card.rate_card.product,
          deleted_at: Time.current)
      end

      it "discards the card" do
        expect(result).to be_success
        expect(plan_rate_card.reload).to be_discarded
      end
    end

    context "when the wallet is deleted" do
      let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, deleted_at: Time.current) }

      it "discards the card" do
        expect(result).to be_success
        expect(plan_rate_card.reload).to be_discarded
      end
    end

    context "when the wallet belongs to another plan" do
      let(:plan_wallet) { create(:plan_wallet, organization:) }

      it "discards the card" do
        expect(result).to be_success
        expect(plan_rate_card.reload).to be_discarded
      end
    end

    context "when the credit allocation is an ongoing_balance credit allocation" do
      let(:allocation) { create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:) }

      it "discards the card" do
        expect(result).to be_success
        expect(plan_rate_card.reload).to be_discarded
      end
    end

    context "when catalog_wallets is off" do
      let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }

      it "discards the card" do
        expect(result).to be_success
        expect(plan_rate_card.reload).to be_discarded
      end
    end

    context "when the card prices a filter of that product" do
      let(:product_filter) { create(:product_filter, organization:) }
      let(:rate_card) { create(:rate_card, organization:, product: product_filter.product, product_filter:) }
      let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, rate_card:) }

      it "discards the card" do
        expect(result).to be_success
        expect(plan_rate_card.reload).to be_discarded
      end

      context "when the credit allocation names that filter" do
        let(:allocation) do
          create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product: nil, product_filter:)
        end

        it "fails with an attached_to_credit_allocations error and keeps the card" do
          expect(result.error.messages).to eq(rate_card: ["attached_to_credit_allocations"])
          expect(plan_rate_card.reload).not_to be_discarded
        end
      end
    end
  end

  context "when the entry is missing" do
    let(:plan_rate_card) { nil }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("applied_rate_card")
    end
  end
end
