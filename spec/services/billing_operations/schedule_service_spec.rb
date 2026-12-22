# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ScheduleService do
  subject(:result) { described_class.call(customer:, timestamp:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone:) }
  let(:timezone) { "UTC" }
  let(:contract) { create(:contract, organization:, customer:, started_at:) }
  let(:started_at) { Time.utc(2026, 1, 1) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing: "arrears", currency: "USD", proration: true) }
  let(:rate) do
    create(:rate_card_rate, organization:, rate_card:, effective_from: rate_effective_from, rate_properties: {"amount" => "31"})
  end
  let(:rate_effective_from) { started_at }
  let(:effective_date) { started_at.to_date }
  let(:cursor) { Time.utc(2026, 2, 1) }
  let(:billing_scope) { ContractRateCard::BILLING_SCOPES.fetch(:cycle) }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, next_billing_at: cursor,
      effective_date:, billing_anchor_date: effective_date)
  end
  let(:timestamp) { cursor }

  before do
    rate
    contract_rate_card
  end

  context "with a scheduled increase on another prepaid contract" do
    let(:start) { Time.utc(2026, 1, 15) }
    let(:boundary) { Time.utc(2026, 1, 25) }
    let(:advance_card) do
      advance_contract = create(:contract, organization:, customer:, started_at: start)
      advance_rate_card = create(:rate_card, :advance, organization:, product:, proration: true)
      [start, boundary].each do |date|
        create(:rate_card_rate, organization:, rate_card: advance_rate_card, effective_from: date, rate_properties: {"amount" => "31"})
      end
      create(:contract_rate_card, organization:, contract: advance_contract, rate_card: advance_rate_card, units: 8,
        effective_date: start.to_date, billing_anchor_date: start.to_date, next_billing_at: start + 1.month)
    end
    let(:renewal) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: advance_card,
        billing_at: start, target_cycle_started_at: start, processed_at: start, invoice: create(:invoice, organization:, customer:, invoice_type: :contract))
    end
    let(:term) do
      create(:contract_rate_card_term, organization:, contract_rate_card: advance_card, units: 10,
        effective_date: Date.new(2026, 1, 20), application_timing: :next_billing_cycle, reconcile_at: boundary)
    end

    before do
      renewal
      term
      allow(Rails.logger).to receive(:error)
    end

    context "when the organization requests deletion before the scheduled increase" do
      before { organization.update!(deletion_requested_at: boundary - 1.day) }

      it "leaves the change due until the contract ends" do
        expect(result).to be_success
        expect(result.billing_operations).to be_empty
        expect(advance_card.units_changes).to be_empty
        expect(term.reload.reconcile_at).to eq(boundary)
      end

      it "bills only the time between the increase and termination" do
        ended_at = boundary + 1.day
        Contracts::TerminateService.call!(contract: advance_card.contract, timestamp: ended_at)

        adjustment = result.billing_operations.sole
        expect(adjustment).to have_attributes(contract_rate_card: advance_card, coverage_started_at: boundary, coverage_ended_at: ended_at)
        expect(adjustment.segments.sole).to have_attributes(units: 10, prepaid_units: 8)
        expect(term.reload.reconcile_at).to be_nil
        expect(described_class.call!(customer:, timestamp:).billing_operations).to be_empty
      end

      it "clears the change without charging it if the contract ends at the boundary" do
        Contracts::TerminateService.call!(contract: advance_card.contract, timestamp: boundary)

        expect(result).to be_success
        expect(result.billing_operations).to be_empty
        expect(term.reload.reconcile_at).to be_nil
      end
    end

    it "keeps the failed change due and schedules the other contract without waiting for a backfill" do
      segment = renewal.segments.order(:position).last
      segment.update!(units: nil)

      expect(result).to be_success
      expect(result.billing_operations.sole.contract_rate_card_id).to eq(contract_rate_card.id)
      expect(advance_card.units_changes).to be_empty
      expect(term.reload.reconcile_at).to eq(boundary)
      expect(Rails.logger).to have_received(:error).with(a_string_including(term.id, "missing_saved_units"))

      segment.update!(units: 8)
      retry_result = described_class.call!(customer:, timestamp:)
      expect(retry_result.billing_operations.sole.segments.sole).to have_attributes(units: 10, prepaid_units: 8)
      expect(term.reload.reconcile_at).to be_nil
      expect(contract_rate_card.billing_operations.count).to eq(1)
    end

    it "rolls back only the failed adjustment if reconciliation fails after creating it" do
      allow(BillingOperations::ReconcileScheduledUnitsService).to receive(:call!).and_wrap_original do |original, **args|
        original.call(**args)
        raise ActiveRecord::RecordInvalid.new(args.fetch(:term))
      end

      expect(result).to be_success
      expect(result.billing_operations.sole.contract_rate_card_id).to eq(contract_rate_card.id)
      expect(advance_card.units_changes).to be_empty
      expect(term.reload.reconcile_at).to eq(boundary)
    end

    it "leaves the term due if a legacy renewal has no coverage end" do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.connection.remove_check_constraint(:billing_operations, name: "billing_operations_coverage_ended_at_null")
        renewal.update_column(:coverage_ended_at, nil) # rubocop:disable Rails/SkipsModelValidations -- simulate a pre-migration renewal

        expect(result).to be_success
        expect(term.reload.reconcile_at).to eq(boundary)
        expect(Rails.logger).to have_received(:error).with(a_string_including(term.id, "missing_saved_units"))
        raise ActiveRecord::Rollback
      end
    end
  end

  it "persists one periodic operation and returns it without advancing the cursor" do
    expect(result).to be_success
    expect(result.billing_operations.sole).to have_attributes(
      organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
      reason: "periodic_continuation", billing_at: cursor,
      target_cycle_started_at: Time.utc(2026, 1, 1), processed_at: nil, cancelled_at: nil
    )
    expect(contract_rate_card.reload.next_billing_at).to eq(cursor)

    expect(described_class.call!(customer:, timestamp:).billing_operations).to be_empty
    expect(contract_rate_card.billing_operations.count).to eq(1)
  end

  context "when the organization is pending deletion" do
    let(:ended_contract) { create(:contract, :terminated, organization:, customer:, started_at:, terminated_at: cursor) }
    let(:ended_card) do
      create(:contract_rate_card, organization:, contract: ended_contract, rate_card:, next_billing_at: cursor,
        effective_date:, billing_anchor_date: effective_date)
    end

    before do
      ended_card
      organization.update!(deletion_requested_at: cursor - 1.hour)
    end

    it "schedules only final coverage for a customer with both active and terminated contracts" do
      expect(result).to be_success
      expect(result.billing_operations.sole).to have_attributes(contract_rate_card: ended_card, coverage_ended_at: cursor)
      expect(contract_rate_card.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
    end
  end

  context "when a due card has no periodic action" do
    let(:billable_metric) do
      create(:billable_metric, organization:, aggregation_type: :sum_agg, recurring: false, field_name: "units")
    end
    let(:product) { create(:product, organization:, billable_metric:) }
    let(:rate_card) do
      create(:rate_card, organization:, product:, billing_timing: "advance", display_on_invoice: false, currency: "USD")
    end

    it "clears the clock without persisting an operation" do
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to be_nil
      expect(ContractRateCard.due_for_billing(timestamp)).not_to include(contract_rate_card)
    end
  end

  context "with fixed advance billing" do
    let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "USD") }
    let(:cursor) { started_at }

    it "persists the opening obligation at the start of coverage" do
      expect(result.billing_operations.sole).to have_attributes(
        action_type: "renew_fixed_advance", billing_at: started_at, target_cycle_started_at: started_at
      )
    end
  end

  context "when a fixed advance clock falls inside completed coverage" do
    let(:started_at) { Time.utc(2026, 11, 1) }
    let(:cursor) { Time.utc(2026, 11, 15) }
    let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "USD") }
    let(:completed_operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:,
        action_type: BillingOperation::ACTION_TYPES.fetch(:renew_fixed_advance),
        billing_at: started_at, target_cycle_started_at: started_at, processed_at: started_at,
        coverage_started_at: started_at, coverage_ended_at: Time.utc(2026, 12, 1))
    end

    before { completed_operation }

    it "resets the clock without creating operations" do
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 12, 1))
      expect(contract_rate_card.billing_operations.pluck(:id)).to eq([completed_operation.id])
    end
  end

  context "with a completed operation in the current cycle" do
    let(:billing_scope) { ContractRateCard::BILLING_SCOPES.fetch(:segment) }
    let(:completed_operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "contract_activation", billing_at: Time.utc(2026, 1, 15),
        target_cycle_started_at: Time.utc(2026, 1, 1), processed_at: Time.utc(2026, 1, 15),
        coverage_started_at: Time.utc(2026, 1, 1), coverage_ended_at: Time.utc(2026, 1, 15))
    end

    before do
      completed_operation
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 15), rate_properties: {"amount" => "62"})
    end

    it "continues the same cycle at the next due date" do
      expect(result.billing_operations.sole).to have_attributes(
        billing_at: Time.utc(2026, 2, 1), target_cycle_started_at: Time.utc(2026, 1, 1),
        coverage_started_at: Time.utc(2026, 1, 15), coverage_ended_at: Time.utc(2026, 2, 1)
      )
      expect(result.billing_operations.sole.reload.segments.sole).to have_attributes(
        started_at: Time.utc(2026, 1, 15), ended_at: Time.utc(2026, 2, 1)
      )
      expect(completed_operation.reload.processed_at).to eq(Time.utc(2026, 1, 15))
    end
  end

  context "with a completed operation from the prior cycle" do
    let(:cursor) { Time.utc(2026, 3, 1) }
    let(:completed_operation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "periodic_continuation", billing_at: Time.utc(2026, 2, 1),
        target_cycle_started_at: Time.utc(2026, 1, 1), processed_at: Time.utc(2026, 2, 1))
    end

    before { completed_operation }

    it "starts the next planned cycle after the latest completion" do
      expect(result.billing_operations.sole).to have_attributes(
        billing_at: Time.utc(2026, 3, 1), target_cycle_started_at: Time.utc(2026, 2, 1)
      )
    end
  end

  context "when an advance card was terminated after its last renewal" do
    let(:contract) do
      create(:contract, :terminated, organization:, customer:, started_at:, terminated_at: Time.utc(2026, 1, 20))
    end
    let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "USD") }
    let(:cursor) { Time.utc(2026, 2, 1) }

    before do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "renew_fixed_advance",
        reason: "contract_activation", billing_at: started_at,
        target_cycle_started_at: started_at, processed_at: started_at)
    end

    it "clears the clock, as no coverage is left to bill" do
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to be_nil
      expect(ContractRateCard.due_for_billing(timestamp)).not_to include(contract_rate_card)
    end
  end

  context "when the schedule has no obligation at all" do
    let(:contract) { create(:contract, organization:, customer:, started_at:, ended_at: Time.utc(2026, 1, 20)) }
    let(:rate_effective_from) { Time.utc(2026, 1, 25) }
    let(:cursor) { started_at }

    it "clears the clock without persisting an operation" do
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to be_nil
    end
  end

  context "when the schedule cannot be built" do
    let(:failure) { BaseService::Result.new.service_failure!(code: "invalid_billing_schedule", message: "Invalid interval") }

    before do
      allow(Billing::RateCards::BuildScheduleService).to receive(:call!)
        .and_raise(failure.error)
    end

    it "keeps the existing cursor without creating operations" do
      expect(result.error).to eq(failure.error)
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
    end
  end

  context "with a future activation and a new rate in the current cycle" do
    let(:billing_scope) { ContractRateCard::BILLING_SCOPES.fetch(:segment) }
    let(:started_at) { Time.utc(2026, 11, 1) }
    let(:effective_date) { Date.new(2026, 11, 1) }
    let(:cursor) { Time.utc(2026, 11, 15) }
    let(:pending_activation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "contract_activation", billing_at: Time.utc(2026, 12, 1),
        target_cycle_started_at: Time.utc(2026, 11, 1))
    end

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 11, 15), rate_properties: {"amount" => "62"})
      pending_activation
    end

    it "schedules the new due obligation without retiming the activation" do
      expect(result.billing_operations.sole).to have_attributes(
        billing_at: Time.utc(2026, 11, 15), target_cycle_started_at: Time.utc(2026, 11, 1),
        reason: "periodic_continuation"
      )
      expect(pending_activation.reload).to have_attributes(
        billing_at: Time.utc(2026, 12, 1), processed_at: nil, reason: "contract_activation"
      )
    end

    context "when the future activation falls before the next natural close" do
      let(:pending_activation) do
        create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
          reason: "contract_activation", billing_at: Time.utc(2026, 11, 20),
          target_cycle_started_at: Time.utc(2026, 11, 1))
      end

      it "does not use the future pending operation as the anchor" do
        expect(result.billing_operations.sole.billing_at).to eq(Time.utc(2026, 11, 15))
        expect(pending_activation.reload.processed_at).to be_nil
      end
    end

    context "when the scope covers the cycle" do
      let(:billing_scope) { ContractRateCard::BILLING_SCOPES.fetch(:cycle) }

      it "keeps the activation and does not schedule an intermediate close" do
        expect(result.billing_operations).to be_empty
        expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 12, 1))
        expect(contract_rate_card.billing_operations.sole).to have_attributes(
          id: pending_activation.id, billing_at: Time.utc(2026, 12, 1),
          processed_at: nil, reason: "contract_activation"
        )
      end
    end
  end

  context "with overdue daily obligations" do
    let(:started_at) { Time.utc(2026, 10, 31) }
    let(:cursor) { Time.utc(2026, 11, 2) }
    let(:timestamp) { Time.utc(2026, 11, 19) }
    let(:rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: started_at,
        billing_interval_count: 1, billing_interval_unit: "day", rate_properties: {"amount" => "31"})
    end
    let(:anchor_at) { Time.utc(2026, 11, 1) }
    let(:anchor_cycle) { started_at }
    let(:anchor_action) { "close_fixed_arrears" }
    let(:anchor_processed_at) { anchor_at }
    let(:anchor_coverage_end) { anchor_at }
    let(:anchor) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: anchor_action,
        billing_at: anchor_at, target_cycle_started_at: anchor_cycle, processed_at: anchor_processed_at,
        coverage_started_at: anchor_cycle, coverage_ended_at: anchor_coverage_end)
    end

    before { anchor }

    it "creates every missing due operation without advancing the processing cursor" do
      expect(result.billing_operations.map(&:billing_at)).to eq((2..19).map { Time.utc(2026, 11, it) })
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      expect(contract_rate_card.billing_operations.where(billing_at: Time.utc(2026, 11, 20)..)).to be_empty
      expect(described_class.call!(customer:, timestamp:).billing_operations).to be_empty
    end

    it "does not reload the preloaded card and contract to create each operation" do
      queries = capture_sql { result }

      expect(result.billing_operations.size).to eq(18)
      expect(queries.grep(/SELECT .*FROM "(contract_rate_cards|contracts)" WHERE "\1"\."id" = .* LIMIT/).size).to eq(0)
    end

    context "with more than 100 overdue obligations across multiple cards" do
      let(:timestamp) { cursor + 104.days }
      let(:other_started_at) { timestamp - 5.days }
      let(:other_start_date) { other_started_at.in_time_zone(timezone).to_date }
      let(:other_cursor) { other_started_at + 1.day }
      let(:other_contract) { create(:contract, organization:, customer:, started_at: other_started_at) }
      let(:other_card) do
        create(:contract_rate_card, organization:, contract: other_contract, rate_card:, next_billing_at: other_cursor,
          effective_date: other_start_date, billing_anchor_date: other_start_date)
      end

      before { other_card }

      it "creates every due obligation in one call without advancing either cursor" do
        expected_dates = (0..104).map { cursor + it.days }
        expect(result.billing_operations.size).to eq(110)
        expect(result.billing_operations.group_by(&:contract_rate_card_id).transform_values { it.map(&:billing_at) })
          .to eq({contract_rate_card.id => expected_dates, other_card.id => expected_dates.last(5)})
        expect(described_class.call!(customer:, timestamp:).billing_operations).to be_empty
        expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
        expect(other_card.reload.next_billing_at).to eq(other_cursor)
      end
    end

    context "when the anchor is pending" do
      let(:anchor_processed_at) { nil }

      it "preserves the pending operation and fills the following days" do
        expect(result.billing_operations.map(&:billing_at)).to eq((2..19).map { Time.utc(2026, 11, it) })
        expect(anchor.reload.processed_at).to be_nil
      end
    end

    context "with a second card whose checkpoint differs" do
      let(:other_contract) { create(:contract, organization:, customer:, started_at:) }
      let(:other_card) do
        create(:contract_rate_card, organization:, contract: other_contract, rate_card:, billing_scope:, next_billing_at: cursor,
          effective_date:, billing_anchor_date: effective_date)
      end

      before do
        create(:billing_operation, organization:, customer:, contract_rate_card: other_card, action_type: anchor_action,
          billing_at: anchor_at, target_cycle_started_at: anchor_cycle, coverage_ended_at: anchor_at)
        create(:billing_operation, organization:, customer:, contract_rate_card: other_card, action_type: anchor_action,
          billing_at: Time.utc(2026, 11, 10), target_cycle_started_at: Time.utc(2026, 11, 9),
          coverage_ended_at: Time.utc(2026, 11, 10))
      end

      it "loads the continuation checkpoints once for both cards and resumes from the latest eligible operation" do
        queries = capture_sql { expect(result).to be_success }
        expect(queries.grep(/SELECT .*FROM "billing_operations"/).size).to eq(4) # pending wake, completed coverage, latest through cutoff, units history
        operations = result.billing_operations.group_by(&:contract_rate_card_id)
        expect(operations.fetch(contract_rate_card.id).map(&:billing_at)).to eq((2..19).map { Time.utc(2026, 11, it) })
        expect(operations.fetch(other_card.id).map(&:billing_at)).to eq((11..19).map { Time.utc(2026, 11, it) })
      end

      context "when the second card bills in advance" do
        let(:advance_card) { create(:rate_card, :advance, organization:, product:) }
        let(:other_card) do
          create(:contract_rate_card, organization:, contract: other_contract, rate_card: advance_card, next_billing_at: cursor,
            effective_date:, billing_anchor_date: effective_date)
        end

        before do
          create(:rate_card_rate, organization:, rate_card: advance_card, effective_from: started_at, billing_interval_unit: "day")
          create(:billing_operation, organization:, customer:, contract_rate_card: other_card, action_type: "renew_fixed_advance",
            billing_at: anchor_at, target_cycle_started_at: anchor_cycle, coverage_started_at: anchor_at, coverage_ended_at: anchor_at + 1.day)
        end

        it "ignores the second card's later checkpoint for the wrong action" do
          operations = result.billing_operations.group_by(&:contract_rate_card_id)
          expect(operations.fetch(contract_rate_card.id).map(&:billing_at)).to eq((2..19).map { Time.utc(2026, 11, it) })
          expect(operations.fetch(other_card.id).map(&:billing_at)).to eq((2..19).map { Time.utc(2026, 11, it) })
        end
      end
    end

    context "with advance billing" do
      let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "USD") }
      let(:anchor_action) { "renew_fixed_advance" }
      let(:anchor_cycle) { anchor_at }
      let(:anchor_coverage_end) { Time.utc(2026, 11, 2) }

      it "persists all missing renewals through the cutoff" do
        expected_dates = (2..19).map { Time.utc(2026, 11, it) }
        expect(result.billing_operations.map(&:billing_at)).to eq(expected_dates)
        expect(result.billing_operations.map(&:target_cycle_started_at)).to eq(expected_dates)
        expect(result.billing_operations.map(&:action_type).uniq).to eq(["renew_fixed_advance"])
      end
    end

    context "with a Los Angeles customer" do
      let(:timezone) { "America/Los_Angeles" }
      let(:started_at) { Time.utc(2026, 10, 31, 7) }
      let(:effective_date) { Date.new(2026, 10, 31) }
      let(:anchor_at) { Time.utc(2026, 11, 1, 7) }
      let(:cursor) { Time.utc(2026, 11, 2, 8) }
      let(:timestamp) { Time.utc(2026, 11, 19, 8) }

      it "uses local billing boundaries across daylight saving" do
        expect(result.billing_operations.map(&:billing_at)).to eq((2..19).map { Time.utc(2026, 11, it, 8) })
      end
    end

    context "when a later operation creation fails" do
      let(:calls) { [] }
      let(:failure) { BaseService::Result.new.single_validation_failure!(field: :base, error_code: "cannot_schedule") }

      before do
        allow(BillingOperations::CreateService).to receive(:call!).and_wrap_original do |original, **attributes|
          calls << attributes
          raise BaseService::FailedResult.new(failure, "cannot schedule") if calls.size == 2

          original.call(**attributes)
        end
      end

      it "rolls back the partial batch and reset cursor" do
        expect(result).to be_failure
        expect(result.billing_operations).to be_empty
        expect(contract_rate_card.billing_operations.reload).to eq([anchor])
        expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      end
    end
  end

  context "with a finite terminated schedule" do
    let(:started_at) { Time.utc(2026, 11, 1) }
    let(:contract) do
      create(:contract, :terminated, organization:, customer:, started_at:,
        ended_at: Time.utc(2026, 11, 4), terminated_at: Time.utc(2026, 11, 5))
    end
    let(:rate) do
      create(:rate_card_rate, organization:, rate_card:, effective_from: started_at,
        billing_interval_count: 1, billing_interval_unit: "day", rate_properties: {"amount" => "31"})
    end
    let(:cursor) { Time.utc(2026, 11, 2) }
    let(:timestamp) { Time.utc(2026, 11, 6) }

    it "fills all remaining due closes even without a future obligation" do
      expect(result.billing_operations.map { [it.billing_at, it.target_cycle_started_at] }).to eq(
        [
          [Time.utc(2026, 11, 2), Time.utc(2026, 11, 1)],
          [Time.utc(2026, 11, 3), Time.utc(2026, 11, 2)],
          [Time.utc(2026, 11, 5), Time.utc(2026, 11, 3)]
        ]
      )
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      expect(described_class.call!(customer:, timestamp:).billing_operations).to be_empty
    end
  end

  context "with an activation already matching the due operation" do
    let(:pending_activation) do
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_fixed_arrears",
        reason: "contract_activation", billing_at: cursor, target_cycle_started_at: Time.utc(2026, 1, 1))
    end

    before { pending_activation }

    it "does not create a duplicate operation" do
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.billing_operations).to eq([pending_activation])
    end
  end

  context "with other customers' due cards" do
    let(:other_customer) { create(:customer, organization:, timezone: "UTC") }
    let(:other_contract) { create(:contract, organization:, customer: other_customer, started_at:) }
    let(:other_card) do
      create(:contract_rate_card, organization:, contract: other_contract, rate_card:, next_billing_at: cursor,
        effective_date:, billing_anchor_date: effective_date)
    end

    before { other_card }

    it "only schedules operations for the requested customer" do
      expect(result.billing_operations.sole.customer_id).to eq(customer.id)
      expect(other_card.billing_operations).to be_empty
    end
  end

  context "with a due card from another organization" do
    let(:other_organization) { create(:organization) }
    let(:other_customer) { create(:customer, organization: other_organization, timezone: "UTC") }
    let(:other_contract) { create(:contract, organization: other_organization, customer: other_customer, started_at:) }
    let(:other_product) { create(:product, :fixed, organization: other_organization) }
    let(:other_rate_card) do
      create(:rate_card, organization: other_organization, product: other_product, billing_timing: "arrears", currency: "USD")
    end
    let(:other_rate) do
      create(:rate_card_rate, organization: other_organization, rate_card: other_rate_card, effective_from: started_at,
        rate_properties: {"amount" => "31"})
    end
    let(:other_card) do
      create(:contract_rate_card, organization: other_organization, contract: other_contract, rate_card: other_rate_card,
        next_billing_at: cursor, effective_date:, billing_anchor_date: effective_date)
    end

    before do
      other_rate
      other_card
    end

    it "does not schedule the foreign tenant's operation" do
      expect(result.billing_operations.sole.customer_id).to eq(customer.id)
      expect(other_card.billing_operations).to be_empty
    end
  end

  context "with a future billing cursor" do
    let(:cursor) { Time.utc(2026, 3, 1) }
    let(:timestamp) { cursor - 1.day }

    it "does not create an operation before the card is due" do
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
    end
  end

  context "when the next obligation is after the timestamp" do
    let(:rate_effective_from) { Time.utc(2026, 2, 15) }

    it "moves the cursor to the future obligation without persisting an operation" do
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.billing_operations).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end
  end

  context "with metered advance billing that has no periodic action" do
    let(:metric) { create(:billable_metric, organization:, aggregation_type: :count_agg, recurring: false) }
    let(:product) { create(:product, :metered, organization:, billable_metric: metric) }
    let(:rate_card) { create(:rate_card, :advance, organization:, product:, currency: "USD") }

    it "does not create periodic operations" do
      expect(contract_rate_card.periodic_billing_action).to be_nil
      expect(result.billing_operations).to be_empty
      expect(contract_rate_card.billing_operations).to be_empty
    end
  end

  context "with a Los Angeles customer timezone" do
    let(:timezone) { "America/Los_Angeles" }
    let(:cursor) { Time.utc(2026, 2, 1, 8) }

    it "uses local midnight for the initial cycle start" do
      expect(result.billing_operations.sole).to have_attributes(
        billing_at: cursor, target_cycle_started_at: Time.utc(2026, 1, 1, 8)
      )
    end
  end

  context "when a later card creation fails" do
    let(:other_contract) { create(:contract, organization:, customer:, started_at:) }
    let(:other_card) do
      create(:contract_rate_card, organization:, contract: other_contract, rate_card:, next_billing_at: cursor,
        effective_date:, billing_anchor_date: effective_date)
    end
    let(:calls) { [] }
    let(:failure) { BaseService::Result.new.single_validation_failure!(field: :base, error_code: "cannot_schedule") }

    before do
      other_card
      allow(BillingOperations::CreateService).to receive(:call!).and_wrap_original do |original, **attributes|
        calls << attributes.fetch(:contract_rate_card).id
        if calls.one?
          original.call(**attributes)
        else
          raise BaseService::FailedResult.new(failure, "cannot schedule")
        end
      end
    end

    it "rolls back all inserted operations and returns no partial records" do
      expect(result).to be_failure
      expect(result.billing_operations).to be_empty
      expect(BillingOperation.where(customer:)).to be_empty
      expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
      expect(other_card.reload.next_billing_at).to eq(cursor)
    end

    context "when called inside an outer transaction" do
      let(:cursor) { Time.utc(2026, 1, 15) }
      let(:timestamp) { Time.utc(2026, 2, 1) }

      it "rolls back all cards while allowing the caller to commit other work" do
        ApplicationRecord.transaction(requires_new: true) do
          expect(result).to be_failure
          expect(result.billing_operations).to be_empty
          contract.update!(purchase_order_number: "committed")
        end

        expect(contract.reload.purchase_order_number).to eq("committed")
        expect(BillingOperation.where(customer:)).to be_empty
        expect(contract_rate_card.reload.next_billing_at).to eq(cursor)
        expect(other_card.reload.next_billing_at).to eq(cursor)
      end
    end
  end

  it "returns not found when the customer is missing" do
    expect(described_class.call(customer: nil, timestamp:)).to be_failure
  end
end
