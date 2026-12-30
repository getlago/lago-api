# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::Segments::CreateService do
  subject(:result) { described_class.call(operation:, obligation:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:start) { Time.utc(2026, 6, 1) }
  let(:boundary) { Time.utc(2026, 6, 16) }
  let(:finish) { Time.utc(2026, 7, 1) }
  let(:contract) { create(:contract, organization:, customer:, started_at: start) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:timing) { :advance }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: timing, proration: true) }
  let(:card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: product.fixed? ? 8 : nil, billing_scope: :cycle,
      billing_anchor_date: start.to_date, effective_date: start.to_date)
  end
  let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: start) }
  let(:second_rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: boundary) }
  let(:schedule) { Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule }
  let(:full_obligation) { schedule.obligation_at(start) }
  let(:change_at) { Time.utc(2026, 6, 10) }
  let(:obligation) do
    first, second = full_obligation.segments
    full_obligation.with(segments: [first.with(started_at: change_at), second], billing_at: change_at)
  end
  let(:operation) do
    create(:billing_operation, organization:, customer:, contract_rate_card: card, action_type: "reconcile_advance_coverage",
      billing_at: change_at, target_cycle_started_at: start, units: 10)
  end

  before do
    rate
    second_rate
  end

  it "saves the requested and prepaid units for each remaining price segment" do
    create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card, action_type: "renew_fixed_advance",
      billing_at: start, target_cycle_started_at: start)
    expect(result).to be_success
    expect(operation.segments.pluck(:rate_card_rate_id, :started_at, :ended_at, :units, :prepaid_units, :proration_ratio)).to eq([
      [rate.id, change_at, boundary, 10, 8, 6.to_d / 30],
      [second_rate.id, boundary, finish, 10, 8, 15.to_d / 30]
    ])
  end

  context "with a fixed card paid in arrears" do
    let(:timing) { :arrears }

    it "keeps the immediate change without creating billable segments" do
      expect(result).to be_success
      expect(operation.segments).to be_empty
    end

    context "when closing a month after a decrease halfway through" do
      let(:second_rate) { nil }
      let(:obligation) { full_obligation }
      let(:operation) do
        create(:billing_operation, organization:, customer:, contract_rate_card: card, action_type: "close_fixed_arrears",
          billing_at: finish, target_cycle_started_at: start)
      end

      before do
        create(:billing_operation, organization:, customer:, contract_rate_card: card, action_type: "reconcile_advance_coverage",
          billing_at: boundary, target_cycle_started_at: start, units: 4)
      end

      it "saves both intervals for audit and sends only the weighted quantity to pricing" do
        expect(result).to be_success
        expect(operation.segments.sole.units_intervals).to eq([
          {"started_at" => start.iso8601(6), "ended_at" => boundary.iso8601(6), "units" => "8.0"},
          {"started_at" => boundary.iso8601(6), "ended_at" => finish.iso8601(6), "units" => "4.0"}
        ])
        segment = BillingOperations::ResolveSegmentsService.call!(operation:).billing_segments.sole
        expect(segment.units).to eq((8 * 15 + 4 * 15) / 30)
        expect(segment.attributes).not_to have_key("units_intervals")
      end
    end
  end

  context "with a metered periodic operation" do
    let(:metric) { create(:sum_billable_metric, organization:, recurring: true, field_name: "quantity") }
    let(:product) { create(:product, :metered, organization:, billable_metric: metric) }
    let(:timing) { :arrears }
    let(:obligation) { full_obligation }
    let(:operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card: card, action_type: "close_metered_arrears",
        billing_at: finish, target_cycle_started_at: start)
    end

    it "saves the schedule ratios without a fixed quantity" do
      expect(result).to be_success
      expect(operation.segments.pluck(:position, :units, :proration_ratio)).to eq([
        [0, nil, 15.to_d / 30], [1, nil, 15.to_d / 30]
      ])
    end
  end
end
