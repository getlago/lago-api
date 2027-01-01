# frozen_string_literal: true

require "rails_helper"

RSpec.describe BillingOperations::ProcessPendingService do
  subject(:result) { described_class.call(customer:, timestamp:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:, timezone: "UTC") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
  let(:product) { create(:product, :fixed, organization:) }
  let(:billing_timing) { "advance" }
  let(:proration) { true }
  let(:rate_card) { create(:rate_card, organization:, product:, billing_timing:, proration:) }
  let(:rate) { create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 1, 1), rate_properties: {"amount" => "31"}) }
  let(:timestamp) { Time.utc(2026, 1, 20) }
  let(:cursor) { Time.utc(2026, 1, 1) }
  let(:card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, units: 8, next_billing_at: cursor,
      effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1))
  end
  let(:renewal_at) { cursor }
  let(:cycle_start) { Time.utc(2026, 1, 1) }
  let(:periodic) do
    create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card, action_type: card.periodic_billing_action,
      billing_at: renewal_at, target_cycle_started_at: cycle_start)
  end
  let(:change_time) { Time.utc(2026, 1, 15, 0, 0, 0, 123456) }
  let(:change) do
    create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card, action_type: "reconcile_advance_coverage",
      reason: :contract_units_change, billing_at: change_time, target_cycle_started_at: cycle_start,
      units: 10)
  end

  before do
    rate
    change if billing_timing == "arrears"
    periodic
    change
  end

  it "bills renewal before its adjustment, retaining the original change time" do
    expect(result).to be_success
    expect(result.invoices.map(&:total_amount_cents)).to eq([24_800, 3400]) # 8 × 3100, then 2 × 3100 × 17/31 (rounded).
    expect(change.reload).to have_attributes(billing_at: change_time, processed_at: timestamp)
    expect(change.segments.sole.started_at).to eq(change_time)
    expect(card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
    expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
  end

  context "when the organization is deactivated" do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated) }

    it "leaves the due operations unprocessed" do
      expect(result).to be_success
      expect(Invoice.where(organization:)).to be_empty
      expect(periodic.reload.processed_at).to be_nil
    end
  end

  context "when billing is paused while the worker waits for the customer lock", transaction: false do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :self_serve) }
    let(:actor) { create(:user, cs_admin: true) }

    it "leaves the renewal and units change unbilled" do
      waiting = Queue.new
      worker = nil
      Customers::LockService.call!(customer:, scope: :billing_schedule, transaction: false) do
        worker = Thread.new do
          ApplicationRecord.connection_pool.with_connection do |connection|
            worker_customer = Customer.includes(:organization).find(customer.id)
            listener = lambda do |event|
              waiting << true if event.payload[:connection] == connection && event.payload[:sql].include?("pg_try_advisory_lock")
            end
            ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
              described_class.call!(customer: worker_customer, timestamp:)
            end
          end
        end

        expect(waiting.pop(timeout: 5)).to be(true)
        Organizations::DeactivateService.call!(organization:, actor:, reason: "payment_overdue")
      end

      Timeout.timeout(10) { worker.value }
      expect(Invoice.where(organization:)).to be_empty
      expect(periodic.reload.processed_at).to be_nil
      expect(change.reload.processed_at).to be_nil
    ensure
      worker.kill.join(1) if worker&.alive?
    end
  end

  context "when the organization requests deletion before the next renewal" do
    let(:next_cycle) { Time.utc(2026, 2, 1) }
    let(:change_time) { next_cycle - 10.minutes }
    let(:timestamp) { next_cycle + 17.minutes }

    before do
      described_class.call!(customer:, timestamp: renewal_at)
      Organization.find(organization.id).update!(deletion_requested_at: next_cycle - 5.minutes)
    end

    it "leaves the saved increase pending when recovery finds the invoice already finalized" do
      recovery = described_class.call!(customer:, timestamp:, recovery_only: true)

      expect(recovery.invoices).to be_empty
      expect(recovery.has_more_operations).to be(false)
      expect(customer.invoices.ids).to eq([periodic.reload.invoice_id])
      expect(change.reload.processed_at).to be_nil
      expect(card.reload.next_billing_at).to eq(next_cycle)
    end

    it "bills the saved increase without starting a new prepaid cycle" do
      expect(result).to be_success
      expect(result.invoices.sole.fees.sole.units).to eq(2)
      expect(change.reload.processed_at).to eq(timestamp)
      expect(card.billing_operations.fixed_advance_renewals).to eq([periodic])
      expect(card.reload.next_billing_at).to eq(next_cycle)
      expect(result.has_more_operations).to be(false)
    end

    it "still bills the last day once the contract has ended" do
      ended_at = next_cycle + 1.day
      Contracts::TerminateService.call!(contract:, timestamp: ended_at)

      scheduled = BillingOperations::ScheduleService.call!(customer:, timestamp: ended_at)
      expect(scheduled.billing_operations.sole).to have_attributes(coverage_started_at: next_cycle, coverage_ended_at: ended_at)
      described_class.call!(customer:, timestamp: ended_at)
      # Ten units at 3100 cents for one day in February.
      expect(scheduled.billing_operations.sole.reload.invoice.total_amount_cents).to eq((10 * 3100.to_d / 28).round)
      expect(card.reload.next_billing_at).to be_nil
    end
  end

  context "when the renewal and units change are due at the same instant" do
    let(:contract) { create(:contract, organization:, customer:, started_at: cursor, consolidate_invoice: false) }
    let(:change_time) { renewal_at }

    it "bills the renewal first even if the change was recorded earlier" do
      change.update!(created_at: periodic.created_at - 1.second)

      expect(result).to be_success
      expect(result.invoices.map(&:id)).to eq([periodic.reload.invoice_id, change.reload.invoice_id])
      expect(result.invoices.map { it.fees.sole.units }).to eq([8, 2])
    end
  end

  it "leaves rate changes pending without blocking a later units change" do
    rate_change = create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card,
      action_type: "reconcile_advance_coverage", reason: :rate_change, units: nil,
      billing_at: change_time - 1.day, target_cycle_started_at: cycle_start)

    expect(result).to be_success
    expect(result.invoices.map { it.fees.sole.units }).to eq([8, 2])
    expect(change.reload.processed_at).to eq(timestamp)
    expect(rate_change.reload).to have_attributes(processed_at: nil, invoice_id: nil)
    expect(result.has_more_operations).to be(false)
  end

  it "releases the customer lock between batches and resumes without rebilling" do
    stub_const("BillingOperations::ProcessPendingService::MAX_PASSES", 2)
    later = create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card,
      action_type: "reconcile_advance_coverage", reason: :contract_units_change, units: 12,
      billing_at: Time.utc(2026, 1, 16), target_cycle_started_at: cursor)

    expect(result.invoices.map { it.fees.sole.units }).to eq([8, 2])
    expect(result.has_more_operations).to be(true)
    expect(later.reload.processed_at).to be_nil

    continuation = described_class.call!(customer:, timestamp:)
    expect(continuation.invoices.sole.fees.sole.units).to eq(2)
    expect(continuation.has_more_operations).to be(false)
  end

  it "attempts a failed scheduled increase only once across processing passes" do
    boundary = Time.utc(2026, 1, 18)
    create(:rate_card_rate, organization:, rate_card:, effective_from: boundary, rate_properties: {"amount" => "31"})
    term = create(:contract_rate_card_term, organization:, contract_rate_card: card, units: 12,
      effective_date: Date.new(2026, 1, 16), application_timing: :next_billing_cycle, reconcile_at: boundary)
    segment = periodic.segments.sole
    segment.update!(units: nil)
    allow(BillingOperations::ReconcileScheduledUnitsService).to receive(:call!).and_call_original

    expect(result).to be_success
    expect(result.invoices.map { it.fees.sole.units }).to eq([8, 2])
    expect(BillingOperations::ReconcileScheduledUnitsService).to have_received(:call!).once
    expect(term.reload.reconcile_at).to eq(boundary)

    segment.update!(units: 8)
    retry_result = BillingOperations::ScheduleService.call!(customer:, timestamp:)
    expect(retry_result.billing_operations.sole.segments.sole).to have_attributes(units: 12, prepaid_units: 10)
    expect(term.reload.reconcile_at).to be_nil
  end

  it "saves both increases against queued coverage before any invoice exists" do
    later = create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card,
      action_type: "reconcile_advance_coverage", reason: :contract_units_change, units: 12,
      billing_at: Time.utc(2026, 1, 16), target_cycle_started_at: cursor)

    expect(customer.invoices).to be_empty
    expect(periodic.segments.sole.units).to eq(8)
    expect(change.segments.sole).to have_attributes(units: 10, prepaid_units: 8)
    expect(later.segments.sole).to have_attributes(units: 12, prepaid_units: 10)
    expect(result.invoices.map { it.fees.sole.units }).to eq([8, 2, 2])
  end

  context "when termination shortens a pending adjustment" do
    let(:replacement) { card.billing_operations.where(action_type: "reconcile_advance_coverage", reason: :contract_termination).sole }

    def terminate
      contract.update!(status: :terminated, terminated_at: timestamp)
      BillingOperations::TerminateService.call!(contract:, timestamp:)
    end

    it "bills the replacement renewal and adjustment once even after a retry" do
      termination = terminate
      BillingOperations::TerminateService.call!(contract:, timestamp:)

      expect(periodic.reload.cancelled_at).to eq(timestamp)
      expect(change.reload.cancelled_at).to eq(timestamp)
      expect(termination.billing_operations).to include(replacement)
      expect(replacement.segments.sole).to have_attributes(units: 10, prepaid_units: 8, ended_at: timestamp)
      expect(result.invoices.map(&:total_amount_cents)).to eq([15_200, 1_000]) # 8 units for 19 days, then 2 extra for 5 days.
      expect(described_class.call!(customer:, timestamp:).invoices).to be_empty
    end

    it "bills only the extra units when the renewal was already billed" do
      renewal = described_class.call!(customer:, timestamp: renewal_at).invoices.sole
      terminate

      expect(result.invoices.sole.total_amount_cents).to eq(1_000) # 2 extra units for 5 days.
      expect(change.reload.segments.sole.ended_at).to eq(Time.utc(2026, 2, 1))
      expect(replacement.reload).to have_attributes(processed_at: timestamp, invoice_id: result.invoices.sole.id)
      expect(replacement.segments.sole).to have_attributes(started_at: change_time, ended_at: timestamp)
      expect(renewal.reload.total_amount_cents).to eq(24_800)
    end

    context "when the price changed after the increase was saved" do
      before do
        described_class.call!(customer:, timestamp: renewal_at)
        create(:rate_card_rate, organization:, rate_card:, effective_from: change_time - 1.day, rate_properties: {"amount" => "62"})
      end

      it "prices the increase at the original rate" do
        terminate

        expect(result.invoices.sole.total_amount_cents).to eq(1_000) # 2 units × 3100 cents × 5/31.
        expect(replacement.segments.sole.rate_card_rate).to eq(rate)
      end
    end

    context "without proration" do
      let(:proration) { false }

      it "charges the extra units once at the full price" do
        terminate

        expect(result.invoices.map(&:total_amount_cents)).to eq([24_800, 6_200]) # 8 × 3100, then 2 × 3100.
      end
    end

    context "when the renewal and increase started together" do
      let(:change_time) { renewal_at }

      it "does not bill the increase a second time when the new renewal already includes it" do
        terminate

        expect(result.invoices.sole.total_amount_cents).to eq(19_000) # 10 units for 19 days.
        expect(replacement.reload).to have_attributes(processed_at: timestamp, invoice_id: nil)
      end
    end

    context "when two increases are still pending" do
      let(:later) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card, action_type: "reconcile_advance_coverage",
          units: 12, billing_at: Time.utc(2026, 1, 16), target_cycle_started_at: cycle_start)
      end

      before { later }

      it "counts the first replacement as prepaid coverage without adding any units history" do
        terminate

        expect(card.units_changes).to eq([change, later])
        expect(result.invoices.map(&:total_amount_cents)).to eq([15_200, 1_000, 800]) # 8 × 19 days, 2 × 5 days, 2 × 4 days.
        expect(card.billing_operations.pending).to be_empty
      end
    end
  end

  context "with two increases on the same day and no due renewal" do
    let(:contract) { create(:contract, organization:, customer:, started_at: cursor, consolidate_invoice: true) }
    let(:later) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card,
        action_type: "reconcile_advance_coverage", units: 13, billing_at: change_time + 1.hour, target_cycle_started_at: cursor)
    end

    before do
      described_class.call!(customer:, timestamp: renewal_at)
      later
    end

    it "reuses the loaded rate card when grouping later adjustments" do
      queries = ActiveRecord::Base.uncached { capture_sql { result } }

      expect(result).to be_success
      expect(queries.grep(/FROM "rate_cards" WHERE "rate_cards"."id" = .* LIMIT/)).to be_empty
    end

    it "groups both increases on one invoice" do
      invoice = result.invoices.sole
      expect(invoice.fees.pluck(:units)).to contain_exactly(2, 3)
      expect([change.reload.invoice_id, later.reload.invoice_id]).to eq([invoice.id, invoice.id])
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
    end
  end

  context "when a renewal and an adjustment share an invoice date" do
    let(:contract) { create(:contract, organization:, customer:, started_at: cursor, consolidate_invoice: true) }
    let(:change_time) { cursor + 12.hours }

    it "consolidates the fees and links both operations to the same invoice" do
      invoice = result.invoices.sole
      expect(invoice.fees.pluck(:units)).to contain_exactly(8, 2)
      expect([periodic.reload.invoice_id, change.reload.invoice_id]).to eq([invoice.id, invoice.id])
    end

    context "with billing near midnight in New York" do
      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
      let(:cycle_start) { Time.utc(2026, 1, 1, 5) }
      let(:cursor) { cycle_start }
      let(:renewal_at) { Time.utc(2026, 1, 1, 23) }
      let(:change_time) { Time.utc(2026, 1, 2, 4, 59) }

      it "shares one invoice across UTC dates on the same local day" do
        expect(result.invoices.sole.fees.pluck(:units)).to contain_exactly(8, 2)
      end

      context "when the change is at local midnight" do
        let(:renewal_at) { Time.utc(2026, 1, 2, 4, 59) }
        let(:change_time) { Time.utc(2026, 1, 2, 5) }

        it "separates the invoices even on the same UTC date" do
          expect(result.invoices.map { it.fees.sole.units }).to eq([8, 2])
        end
      end
    end

    context "with a renewal on another card" do
      let(:other_rate_card) { create(:rate_card, :advance, organization:, product: create(:product, :fixed, organization:), currency: rate_card.currency) }
      let(:other_card) do
        create(:rate_card_rate, organization:, rate_card: other_rate_card, effective_from: cursor, rate_properties: {"amount" => "31"})
        create(:contract_rate_card, organization:, contract:, rate_card: other_rate_card, units: 3, next_billing_at: cursor,
          effective_date: cursor.to_date, billing_anchor_date: cursor.to_date)
      end
      let(:other_renewal) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: other_card,
          action_type: "renew_fixed_advance", billing_at: cursor, target_cycle_started_at: cursor)
      end

      it "includes the compatible fees from both cards" do
        other_renewal
        expect(result.invoices.sole.fees.pluck(:units)).to contain_exactly(8, 2, 3)
        expect(other_renewal.reload.invoice_id).to eq(change.reload.invoice_id)
      end
    end

    context "when the adjustment is missing its prepaid units" do
      before { change.segments.sole.update!(prepaid_units: nil) }

      it "bills the renewal alone and retries the adjustment on its own invoice" do
        expect(result).to be_failure
        expect(result.invoices.sole.fees.sole.units).to eq(8)
        expect(change.reload.processed_at).to be_nil
        change.segments.sole.update!(prepaid_units: 8)

        retry_result = described_class.call!(customer:, timestamp:)
        expect(retry_result.invoices.sole.fees.sole.units).to eq(2)
        expect(change.reload.invoice_id).not_to eq(periodic.reload.invoice_id)
        expect(customer.invoices.count).to eq(2)
      end
    end
  end

  context "with arrears billing" do
    let(:billing_timing) { "arrears" }
    let(:cursor) { Time.utc(2026, 2, 1) }
    let(:timestamp) { cursor }
    let(:change_time) { Time.utc(2026, 1, 15) }

    context "when the cycle is still open" do
      let(:timestamp) { change_time + 1.day }

      it "records the change without invoicing or moving the next billing date" do
        expect(result).to be_success
        expect(result.invoices).to be_empty
        expect(change.reload).to have_attributes(processed_at: timestamp, invoice_id: nil)
        expect(periodic.reload.processed_at).to be_nil
        expect(card.reload.next_billing_at).to eq(cursor)
      end
    end

    it "completes reconciliation without an invoice and bills the quantity history periodically" do
      expect(result.invoices.sole.total_amount_cents).to eq(24_800 + 3400) # 8 units all month plus 2 units for 17 days.
      expect(change.reload).to have_attributes(processed_at: timestamp, invoice_id: nil)
      expect(change.segments).to be_empty
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 3, 1))
    end
  end

  context "with multiple units changes" do
    before do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card, action_type: "reconcile_advance_coverage",
        reason: :contract_units_change, billing_at: Time.utc(2026, 1, 16), target_cycle_started_at: Time.utc(2026, 1, 1),
        units: 8)
    end

    it "uses the quantities saved for each queued change" do
      expect(card.units_changes.order(:billing_at).map { it.segments.sole }.map { [it.units, it.prepaid_units] }).to eq([[10, 8], [8, 10]])
      expect(result.invoices.map(&:total_amount_cents)).to eq([24_800, 3400]) # The decrease does not refund coverage bought on 15 January.
      expect(card.units_changes.pending).to be_empty
    end
  end

  context "with overdue periodic operations" do
    let(:timestamp) { Time.utc(2026, 4, 1) }
    let(:later_operation) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: card, action_type: card.periodic_billing_action,
        billing_at: Time.utc(2026, 2, 1), target_cycle_started_at: Time.utc(2026, 2, 1))
    end

    before { later_operation }

    it "processes only one periodic operation for the card while completing earlier reconciliation" do
      expect(result.invoices.map(&:total_amount_cents)).to eq([24_800, 3400]) # January renewal plus the additional coverage from 15 January.
      expect(periodic.reload.processed_at).to eq(timestamp)
      expect(change.reload.processed_at).to eq(timestamp)
      expect(later_operation.reload.processed_at).to be_nil
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
    end
  end

  context "when scheduling fails" do
    let(:failure) { BillingOperations::ScheduleService::Result.new.single_validation_failure!(field: :operation, error_code: "value_is_invalid") }

    it "bills saved operations and leaves an adjustment waiting for its missing renewal" do
      other_contract = create(:contract, organization:, customer:, started_at: cursor)
      other_card = create(:contract_rate_card, organization:, contract: other_contract, rate_card:, units: 8,
        effective_date: cursor.to_date, billing_anchor_date: cursor.to_date, next_billing_at: cursor)
      waiting = create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: other_card,
        action_type: "reconcile_advance_coverage", billing_at: change_time, units: 10, target_cycle_started_at: cursor)
      allow(BillingOperations::ScheduleService).to receive(:call).and_return(failure)

      expect(result.error).to eq(failure.error)
      expect(result.invoices.map { [it.status, it.total_amount_cents] }).to eq([["finalized", 24_800], ["finalized", 3400]])
      expect(waiting.reload.processed_at).to be_nil
    end

    context "with a saved renewal and an adjustment on the same local day" do
      let(:contract) { create(:contract, organization:, customer:, started_at: cursor, consolidate_invoice: true) }
      let(:change_time) { cursor + 12.hours }

      it "keeps both operations on the same invoice" do
        allow(BillingOperations::ScheduleService).to receive(:call).and_return(failure)

        expect(result.error).to eq(failure.error)
        expect(result.invoices.sole.fees.pluck(:units)).to contain_exactly(8, 2)
      end
    end

    it "finalizes invoices committed before a later scheduling failure" do
      allow(BillingOperations::ScheduleService).to receive(:call).and_return(BillingOperations::ScheduleService::Result.new, failure)

      expect(result.error).to eq(failure.error)
      expect(periodic.reload.invoice).to be_finalized
      expect(change.reload.invoice).to be_finalized
    end
  end

  context "when one periodic invoice fails" do
    let(:other_contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
    let(:other_cursor) { Time.utc(2026, 2, 1) }
    let(:other_anchor) { Date.new(2026, 1, 1) }
    let(:other_card) do
      create(:contract_rate_card, organization:, contract: other_contract, rate_card:, units: 8,
        effective_date: Date.new(2026, 1, 1), billing_anchor_date: other_anchor, next_billing_at: other_cursor)
    end
    let(:other_change_time) { Time.utc(2026, 1, 16) }
    let(:other_cycle) { Time.utc(2026, 1, 1) }
    let(:later_change_time) { Time.utc(2026, 1, 17) }
    let(:later_cycle) { other_cycle }
    let(:other_change) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: other_card, action_type: "reconcile_advance_coverage",
        reason: :contract_units_change, billing_at: other_change_time, target_cycle_started_at: other_cycle, units: 10)
    end
    let(:later_change) do
      create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: other_card, action_type: "reconcile_advance_coverage",
        reason: :contract_units_change, billing_at: later_change_time, target_cycle_started_at: later_cycle, units: 11)
    end
    let(:other_periodic) { nil }
    let(:previous_ratio) { 1 }
    let(:previous_renewal) do
      create(:billing_operation, organization:, customer:, contract_rate_card: other_card, action_type: "renew_fixed_advance",
        billing_at: Time.utc(2026, 1, 1), target_cycle_started_at: Time.utc(2026, 1, 1), processed_at: Time.utc(2026, 1, 1))
    end
    let(:failed_attempts) { [] }
    let(:billing_failure) do
      BillingOperations::ComputeInvoiceService::Result.new.tap do |failure|
        failure.single_validation_failure!(field: :invoice, error_code: "value_is_invalid")
      end
    end

    before do
      previous_renewal.segments.create!(organization:, rate_card_rate: rate, position: 0,
        started_at: Time.utc(2026, 1, 1), ended_at: other_cursor, proration_ratio: previous_ratio, units: 8)
      other_change
      other_periodic
      later_change
      allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_wrap_original do |original, **arguments|
        if arguments.fetch(:segments_by_operation).keys.any? { it.contract_rate_card_id == card.id }
          failed_attempts << card.id
          billing_failure.raise_if_error!
        end
        original.call(**arguments)
      end
    end

    it "bills independent adjustments, leaves dependent changes pending and returns the original error" do
      expect(result).to be_failure
      expect(result.error).to eq(billing_failure.error)
      expect(result.invoices.map(&:total_amount_cents)).to eq([3200, 1500]) # 2 × 3100 × 16/31, then 1 × 3100 × 15/31.
      expect(other_change.reload.processed_at).to eq(timestamp)
      expect(later_change.reload.processed_at).to eq(timestamp)
      expect(periodic.reload.processed_at).to be_nil
      expect(change.reload.processed_at).to be_nil
      expect(card.reload.next_billing_at).to eq(cursor)
      expect(failed_attempts).to eq([card.id])
    end

    context "when another card needs reconciliation before its renewal" do
      let(:other_cursor) { Time.utc(2026, 1, 10) }
      let(:other_anchor) { Date.new(2026, 1, 10) }
      let(:previous_ratio) { 9.to_d / 31 } # The saved renewal covers January 1 through January 9.
      let(:other_change_time) { Time.utc(2026, 1, 5) }
      let(:later_change_time) { Time.utc(2026, 1, 15) }
      let(:later_cycle) { Time.utc(2026, 1, 10) }
      let(:other_periodic) do
        create(:billing_operation, :with_plan, organization:, customer:, contract_rate_card: other_card, action_type: "renew_fixed_advance",
          billing_at: other_cursor, target_cycle_started_at: other_cursor)
      end

      it "continues independent work across multiple processing passes" do
        expect(result).to be_failure
        expect(result.error).to eq(billing_failure.error)
        expect(result.invoices.map(&:total_amount_cents)).to eq([1000, 31_000, 2600])
        # 2 × 3100 × 5/31 before renewal; 10 × 3100 at renewal; 1 × 3100 × 26/31 afterward.
        expect(other_change.reload.processed_at).to eq(timestamp)
        expect(other_periodic.reload.processed_at).to eq(timestamp)
        expect(later_change.reload.processed_at).to eq(timestamp)
        expect(periodic.reload.processed_at).to be_nil
        expect(change.reload.processed_at).to be_nil
        expect(failed_attempts).to eq([card.id])
      end
    end
  end

  context "when reconciliation fails" do
    let(:billing_failure) do
      BillingOperations::ComputeInvoiceService::Result.new.tap do |failure|
        failure.single_validation_failure!(field: :invoice, error_code: "value_is_invalid")
      end
    end

    before do
      allow(BillingOperations::ComputeInvoiceService).to receive(:call!).and_wrap_original do |original, **arguments|
        billing_failure.raise_if_error! if arguments.fetch(:segments_by_operation).keys.any?(&:units_change?)
        original.call(**arguments)
      end
    end

    it "preserves the periodic invoice and returns the reconciliation error" do
      expect(result).to be_failure
      expect(result.error).to eq(billing_failure.error)
      expect(result.invoices.sole.total_amount_cents).to eq(24_800) # 8 × 3100 for the full period.
      expect(periodic.reload.processed_at).to eq(timestamp)
      expect(change.reload.processed_at).to be_nil
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 2, 1))
    end
  end
end
