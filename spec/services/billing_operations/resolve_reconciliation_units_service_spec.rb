# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ResolveReconciliationUnitsService do
  subject(:result) { described_class.call(operation:, obligation:) }

  let(:operation) do
    create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
      reason: "contract_units_change", billing_at: change_time, target_cycle_started_at: cycle.started_at,
      units: 10)
  end
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 3, 1, 5)) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:proration) { true }
  let(:rate_card) { create(:rate_card, :advance, organization:, product:, proration:) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 8,
      effective_date: Date.new(2026, 3, 1), billing_anchor_date: Date.new(2026, 3, 1))
  end
  let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 3, 1, 5)) }
  let(:schedule) { Billing::RateCards::BuildScheduleService.call!(contract_rate_card:).schedule }
  let(:full_obligation) { schedule.obligation_at(Time.utc(2026, 3, 1, 5)) }
  let(:cycle) { full_obligation.cycle }
  let(:obligation) { full_obligation.with(segments: [full_obligation.segments.sole.with(started_at: change_time)]) }
  let(:inputs) { result.inputs.values.sole }
  let(:change_time) { Time.utc(2026, 3, 15, 16, 30) }
  let(:previous_invoice) { create(:invoice, organization:, customer:, invoice_type: :contract) }
  let(:previous_operation) do
    create(:billing_operation, organization:, customer:, contract_rate_card:, invoice: previous_invoice,
      action_type: "renew_fixed_advance", billing_at: cycle.started_at, target_cycle_started_at: cycle.started_at,
      processed_at: cycle.started_at)
  end
  let(:saved_units) { 8 }
  let(:save_segment) { true }
  let(:saved_ended_at) { cycle.ended_at }

  before do
    rate
    operation
    if previous_operation && save_segment
      previous_operation.segments.create!(organization:, position: 0, rate_card_rate: rate,
        started_at: cycle.started_at, ended_at: saved_ended_at, proration_ratio: 1, units: saved_units)
    end
  end

  %i[coverage_started_at coverage_ended_at].each do |column|
    it "refuses to bill again when the original renewal has no #{column}" do
      # Legacy rows can predate the NOT VALID constraints. Roll the constraint change back with the example.
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.remove_check_constraint(:billing_operations, name: "billing_operations_#{column}_null")
        previous_operation.update_column(column, nil) # rubocop:disable Rails/SkipsModelValidations -- simulate a pre-migration renewal

        expect(result).to be_failure
        expect(result.error.messages).to eq(operation: ["missing_saved_units"])
        raise ActiveRecord::Rollback
      end
    end
  end

  it "uses the quantities saved on the completed operation" do
    expect(inputs).to include(units: 10, prepaid_units: 8)
  end

  it "does not query invoices or fees to resolve prepaid units" do
    queries = capture_sql { result }

    expect(result).to be_success
    expect(inputs.fetch(:prepaid_units)).to eq(8)
    expect(queries.grep(/FROM "(?:invoices|fees)"/)).to be_empty
  end

  it "prorates the extra coverage from the exact change time" do
    # There are 395.5 hours left in the 743-hour cycle that includes the spring DST transition.
    expect(inputs.fetch(:proration_ratio)).to be_within(1e-25).of(395.5.to_d / 743)
  end

  context "when the renewal covers a partial calendar period" do
    before do
      previous_operation.segments.sole.update!(started_at: change_time, proration_ratio: 16.to_d / 31)
    end

    it "keeps the original calendar ratio when buying extra units for the same coverage" do
      expect(inputs.fetch(:proration_ratio)).to eq(previous_operation.segments.sole.reload.proration_ratio)
    end
  end

  context "without proration" do
    let(:proration) { false }

    it "charges the full price of the additional units" do
      expect(inputs).to include(units: 10, prepaid_units: 8, proration_ratio: 1)
    end
  end

  context "when saved units are zero" do
    let(:saved_units) { 0 }

    it "accepts zero as a saved quantity" do
      expect(result).to be_success
      expect(inputs.fetch(:prepaid_units)).to eq(0)
    end
  end

  context "when a billed segment has no saved quantity" do
    let(:saved_units) { nil }

    it "returns an error without querying invoices or fees" do
      queries = capture_sql { result }

      expect(result).to be_failure
      expect(result.error.messages).to eq(operation: ["missing_saved_units"])
      expect(queries.grep(/FROM "(?:invoices|fees)"/)).to be_empty
    end
  end

  context "when billed coverage has no saved segments" do
    let(:save_segment) { false }

    it "returns an error" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(operation: ["missing_saved_units"])
    end

    it "ignores coverage ending exactly at the change time" do
      previous_operation.update!(coverage_ended_at: change_time)

      expect(result).to be_success
      expect(inputs.fetch(:prepaid_units)).to eq(0)
    end
  end

  context "when queued coverage ends inside the new adjustment" do
    let(:boundary) { Time.utc(2026, 3, 20, 4) }
    let(:prior_change) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "reconcile_advance_coverage",
        billing_at: change_time - 1.day, target_cycle_started_at: cycle.started_at,
        coverage_started_at: change_time - 1.day, coverage_ended_at: boundary, units: 9)
    end

    before do
      prior_change.segments.create!(organization:, position: 0, rate_card_rate: rate,
        started_at: prior_change.billing_at, ended_at: boundary, proration_ratio: 1, units: 9)
    end

    it "uses the renewal alone after the earlier increase expires" do
      expect(result.inputs.map { |segment, values| [segment.started_at, segment.ended_at, values[:prepaid_units]] }).to eq([
        [change_time, boundary, 9], [boundary, cycle.ended_at, 8]
      ])
      # 107.5 and 288 hours respectively in a 743-hour March.
      expect(result.inputs.values.pluck(:proration_ratio)).to match([
        be_within(1e-25).of(107.5.to_d / 743), be_within(1e-25).of(288.to_d / 743)
      ])
    end

    context "without proration" do
      let(:proration) { false }

      it "does not charge the same full price twice" do
        expect(inputs).to include(units: 10, prepaid_units: 9, proration_ratio: 1)
      end
    end

    it "does not split when an expiring decrease leaves prepaid coverage unchanged" do
      prior_change.segments.sole.update!(units: 5)
      expect(inputs).to include(units: 10, prepaid_units: 8)
    end
  end

  context "when only part of billed coverage has a saved quantity" do
    let(:saved_ended_at) { change_time }

    before do
      previous_operation.segments.create!(organization:, position: 1, rate_card_rate: rate,
        started_at: change_time, ended_at: cycle.ended_at, proration_ratio: 1, units: nil)
    end

    it "returns an error instead of ignoring the incomplete segment" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(operation: ["missing_saved_units"])
    end
  end

  context "when missing quantities belong to other billing work" do
    let(:other_card) { create(:contract_rate_card, organization:, contract:) }

    before do
      create(:billing_operation, organization:, customer:, contract_rate_card: other_card, invoice: previous_invoice,
        action_type: "renew_fixed_advance", target_cycle_started_at: cycle.started_at, processed_at: cycle.started_at)
      create(:billing_operation, organization:, customer:, contract_rate_card:, invoice: previous_invoice,
        action_type: "renew_fixed_advance", target_cycle_started_at: cycle.ended_at, processed_at: cycle.started_at)
      create(:billing_operation, organization:, customer:, contract_rate_card:, invoice: previous_invoice,
        action_type: "renew_fixed_advance", target_cycle_started_at: cycle.started_at, cancelled_at: change_time, cancellation_reason: :contract_termination)
    end

    it "uses only earlier coverage for the same card and cycle" do
      expect(result).to be_success
      expect(inputs.fetch(:prepaid_units)).to eq(8)
    end
  end

  context "when a billed reconciliation has no saved quantity" do
    let(:previous_adjustment) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, invoice: previous_invoice,
        action_type: "reconcile_advance_coverage", billing_at: change_time - 1.day,
        target_cycle_started_at: cycle.started_at, processed_at: change_time - 1.day,
        units: 9)
    end

    before do
      previous_adjustment.segments.create!(organization:, position: 0, rate_card_rate: rate,
        started_at: change_time - 1.day, ended_at: cycle.ended_at, proration_ratio: 1, units: nil)
    end

    it "returns an error even when the renewal has saved quantities" do
      expect(result).to be_failure
      expect(result.error.messages).to eq(operation: ["missing_saved_units"])
    end

    it "does not hide missing units when another change covers the same window" do
      earlier = create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: "reconcile_advance_coverage", billing_at: change_time - 2.days, target_cycle_started_at: cycle.started_at)
      earlier.segments.create!(organization:, position: 0, rate_card_rate: rate,
        started_at: earlier.billing_at, ended_at: cycle.ended_at, proration_ratio: 1, units: 9)

      expect(result).to be_failure
      expect(result.error.messages).to eq(operation: ["missing_saved_units"])
    end
  end

  context "when an operation completed without an invoice or saved quantities" do
    let(:previous_invoice) { nil }
    let(:saved_units) { nil }

    it "does not treat the operation as billed coverage" do
      expect(result).to be_success
      expect(inputs).to include(units: 10, prepaid_units: 0)
    end
  end

  context "without an earlier operation" do
    let(:previous_operation) { nil }

    it "uses zero prepaid units and the remaining fraction of the calendar period across DST" do
      expect(result).to be_success
      expect(inputs.fetch(:prepaid_units)).to eq(0)
      expect(inputs.fetch(:proration_ratio)).to be_within(1e-25).of(395.5.to_d / 743)
    end
  end
end
