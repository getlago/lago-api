# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Late payments for standalone advance fees across a rate change" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD") }
  let(:billable_metric) { create(:sum_billable_metric, organization:, field_name: "quantity") }
  let(:product) { create(:product, :standalone, organization:, billable_metric:) }
  let(:rate_card) do
    create(:rate_card, :advance, organization:, product:, currency: "USD", display_on_invoice: false, regroup_paid_fees: :invoice)
  end
  let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
  let(:contract) { organization.contracts.find_by!(external_id: "late-advance-contract") }
  let(:card) { contract.applied_rate_cards.sole }
  let(:start_at) { Time.utc(2027, 1, 1) }
  let(:change_at) { Time.utc(2027, 1, 15) }
  let(:end_at) { Time.utc(2027, 2, 1) }
  let(:fee_api_version) { "v1" }
  let(:first_event_at) { start_at + 5.days }
  let(:periodic_operation) { card.billing_operations.periodic.sole }
  let(:recoveries) { card.billing_operations.where(reason: :late_payment) }
  let(:non_advance) do
    create(:fee, organization:, billing_entity: customer.billing_entity, invoice: nil, subscription: nil,
      contract:, contract_rate_card: card, invoiceable: product, rate_card_rate: rate_card.rates.find_by!(effective_from: start_at),
      fee_type: :product, amount_currency: "USD", units: 1, payment_status: :pending, pay_in_advance: false,
      properties: {"charges_from_datetime" => start_at.iso8601(6),
                   "charges_to_datetime" => BillingSegment.inclusive_end(change_at).iso8601(6)})
  end

  around do |example|
    travel_to(Time.utc(2026, 12, 31))
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create(:tax, :applied_to_billing_entity, organization:, billing_entity: customer.billing_entity, rate: 20)
    create(:rate_card_rate, organization:, rate_card:, effective_from: start_at, rate_properties: {"amount" => "1"})
    create(:rate_card_rate, organization:, rate_card:, effective_from: change_at, rate_properties: {"amount" => "2"})

    api_call do
      post_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/applied_rate_cards", {
        applied_rate_card: {rate_card_code: rate_card.code, billing_scope:}
      })
    end
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        external_id: "late-advance-contract", code: "late-advance-contract", external_customer_id: customer.external_id,
        plan_code: catalog_plan.code, started_at: start_at.iso8601
      }})
    end
    travel_to(start_at + 5.minutes) { clock_job { Clock::ActivateContractsJob.perform_now } }
  end

  shared_examples "regrouping a late payment" do
    let(:shortened_end) { Time.utc(2027, 1, 10) }

    it "recovers the original fee window when a new rate shortens the segment" do
      fee = record_fee(at: first_event_at, units: 1)
      travel_to(first_event_at + 1.day) do
        api_call do
          post_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates", {rate: {
            code: "intermediate", effective_from: shortened_end.iso8601, rate_model: "standard",
            billing_interval_unit: "month", rate_properties: {amount: "3"}
          }})
        end
      end

      expect_original_window_recovery(fee)
    end

    it "recovers the original fee window when termination shortens the segment" do
      fee = record_fee(at: first_event_at, units: 1)
      travel_to(shortened_end) do
        api_call { delete_with_token(organization, "/api/v2/contracts/#{contract.external_id}") }
      end

      expect_original_window_recovery(fee)
    end

    it "regroups both fee windows once when a pending rate is deleted between events" do
      shorter = record_fee(at: first_event_at, units: 1)
      travel_to(first_event_at + 1.day) do
        pending_rate = rate_card.rates.find_by!(effective_from: change_at)
        api_call { delete_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{pending_rate.code}") }
      end
      longer = record_fee(at: first_event_at + 2.days, units: 2)
      expect(shorter.properties["charges_to_datetime"]).to eq(BillingSegment.inclusive_end(change_at).iso8601(6))
      expect(longer.properties["charges_to_datetime"]).to eq(BillingSegment.inclusive_end(end_at).iso8601(6))

      travel_to(end_at + 1.minute) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }
      travel_to(end_at + 2.minutes) { mark_paid(longer) }
      travel_to(end_at + 3.minutes) do
        mark_paid(shorter)
        perform_all_enqueued_jobs

        invoice = customer.invoices.sole
        expect(invoice.fees).to contain_exactly(shorter, longer)
        expect(recoveries.completed.find_by!(coverage_ended_at: end_at).invoice_id).to eq(invoice.id)
        expect(recoveries.pending).to be_empty
      end
    end

    it "uses the regular invoice when payment succeeds before the owning operation processes" do
      fee = record_fee(at: first_event_at, units: 1)
      expect(fee.properties).to include(
        "charges_from_datetime" => start_at.iso8601(6),
        "charges_to_datetime" => BillingSegment.inclusive_end(change_at).iso8601(6)
      )
      expect(card.reload.next_billing_at).to eq(first_regroup_at)

      cutoff = first_regroup_at + 1.minute
      travel_to(cutoff) do
        Clock::ScheduleBillingOperationsJob.perform_now
        perform_all_enqueued_jobs(only: [BillingOperations::ScheduleJob])
        expect(periodic_operation).to have_attributes(coverage_ended_at: first_regroup_at, processed_at: nil)
        expect(periodic_operation.segments.first).to have_attributes(started_at: start_at, ended_at: change_at)
      end

      travel_to(cutoff + 1.minute) do
        mark_paid(fee)
        expect(fee.reload.succeeded_at).to be > cutoff
        expect(recoveries).to be_empty

        # The worker may capture its due-operation timestamp before it acquires the billing lock.
        BillingOperations::ProcessService.call!(customer:, timestamp: cutoff)
        expect(periodic_operation.reload.invoice).to have_attributes(invoice_type: "advance_charges",
          status: "finalized", payment_status: "succeeded", total_amount_cents: 120) # $1 + 20% tax
        expect(periodic_operation.invoice&.fees).to contain_exactly(fee)
        expect(customer.invoices).to contain_exactly(periodic_operation.invoice)
        expect(recoveries).to be_empty
      end
    end

    it "recovers late fees on paid invoices without reopening the owner or moving the cursor" do
      first, second, third, pending, failed = (1..5).map do |units|
        record_fee(at: first_event_at + units.minutes, units:)
      end

      # Cover both a previously invoiced owner and a completed owner that had no paid fees.
      regular_fee = record_fee(at: first_event_at + 6.minutes, units: 6) if billing_scope == "cycle"
      at_close = first_regroup_at + 5.minutes
      travel_to(at_close) do
        mark_paid(regular_fee) if regular_fee
        clock_job { Clock::ScheduleBillingOperationsJob.perform_now }
      end
      expect(periodic_operation).to have_attributes(processed_at: at_close)
      expect(periodic_operation.invoice_id.present?).to eq(billing_scope == "cycle")
      original_operation = periodic_operation.attributes
      original_invoice = periodic_operation.invoice&.attributes
      original_fee_ids = periodic_operation.invoice&.fees&.ids
      cursor = card.reload.next_billing_at
      expect(cursor).to eq((billing_scope == "cycle") ? end_at + 1.month : end_at)
      first_snapshot = fee_snapshot(first)
      expect(first_snapshot.last).to include("tax_rate" => 20, "amount_cents" => 20)

      late_payment_at = at_close + 5.minutes
      other_window = record_fee(at: late_payment_at, units: 7)
      travel_to(late_payment_at) do
        mark_paid(first)
        mark_paid(second)
        mark_paid(non_advance)
        mark_paid(other_window)
        update_fee(failed.id, {payment_status: "failed"}, perform_jobs: false)
        recovery = recoveries.pending.sole
        expect(recovery).to have_attributes(
          target_cycle_started_at: start_at, billing_at: late_payment_at,
          coverage_started_at: start_at, coverage_ended_at: change_at
        )
        expect(recovery.segments.sole).to have_attributes(
          started_at: start_at, ended_at: change_at, rate_card_rate_id: first.rate_card_rate_id
        )
        expect(first.reload.invoice_id).to be_nil
      end

      travel_to(late_payment_at + 1.minute) do
        mark_paid(first)
        expect(first.reload.succeeded_at).to eq(late_payment_at)
        expect(recoveries.pending.count).to eq(1)

        perform_all_enqueued_jobs
        recovery = recoveries.completed.sole
        expect(recovery.invoice).to have_attributes(invoice_type: "advance_charges", status: "finalized",
          payment_status: "succeeded", fees_amount_cents: 300, taxes_amount_cents: 60, total_amount_cents: 360)
        expect(recovery.invoice.fees).to contain_exactly(first, second) # ($1 + $2) plus 20% tax
        expect(fee_snapshot(first)).to eq(first_snapshot)
        expect([third, pending, failed, non_advance, other_window].map { |fee| fee.reload.invoice_id }).to all(be_nil)
      end

      travel_to(late_payment_at + 5.minutes) do
        mark_paid(third)
        expect(recoveries.pending.count).to eq(1)
        expect(enqueued_jobs(only: [BillingOperations::ProcessJob])).not_to be_empty
        queue_adapter.enqueued_jobs.reject! { |job| job[:job] == BillingOperations::ProcessJob }
        clock_job { Clock::ProcessBillingOperationsJob.perform_now }

        expect(recoveries.completed.count).to eq(2)
        expect(recoveries.completed.pluck(:invoice_id).uniq.size).to eq(2)
        expect(third.reload.invoice).to have_attributes(status: "finalized", payment_status: "succeeded",
          total_amount_cents: 360) # $3 plus 20% tax
        expect(third.invoice.fees).to contain_exactly(third)

        expect { clock_job { Clock::ProcessBillingOperationsJob.perform_now } }.not_to change { customer.invoices.count }
        expect(card.reload.next_billing_at).to eq(cursor)
        expect(periodic_operation.reload.attributes).to eq(original_operation)
        expect(periodic_operation.invoice&.reload&.attributes).to eq(original_invoice)
        expect(periodic_operation.invoice&.fees&.ids).to eq(original_fee_ids)
      end
    end
  end

  context "with cycle billing" do
    let(:billing_scope) { "cycle" }
    let(:first_regroup_at) { end_at }

    include_examples "regrouping a late payment"
  end

  context "with segment billing" do
    let(:billing_scope) { "segment" }
    let(:first_regroup_at) { change_at }
    let(:fee_api_version) { "v2" }

    include_examples "regrouping a late payment"
  end

  def record_fee(at:, units:)
    transaction_id = SecureRandom.uuid
    travel_to(at) do
      create_event({
        external_contract_id: contract.external_id, code: billable_metric.code, transaction_id:,
        timestamp: at.to_i, properties: {quantity: units}
      })
    end
    Fee.where(contract:, contract_rate_card: card).find_by!(pay_in_advance_event_transaction_id: transaction_id)
  end

  def mark_paid(fee)
    api_call(perform_jobs: false) do
      put_with_token(organization, "/api/#{fee_api_version}/fees/#{fee.id}", {fee: {payment_status: "succeeded"}})
    end
  end

  def expect_original_window_recovery(fee)
    travel_to(end_at + 1.minute) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }
    owner = card.billing_operations.periodic.completed.find_by!(coverage_started_at: start_at)
    expect(owner.segments.first.ended_at).to eq(shortened_end)
    cursor = card.reload.next_billing_at
    snapshot = fee_snapshot(fee)

    travel_to(end_at + 1.day) do
      mark_paid(fee)
      perform_all_enqueued_jobs

      recovery = recoveries.completed.sole
      expect(recovery).to have_attributes(coverage_started_at: start_at, coverage_ended_at: change_at, billing_at: Time.current)
      expect(recovery.segments.sole).to have_attributes(started_at: start_at, ended_at: change_at)
      expect(recovery.invoice).to eq(customer.invoices.sole)
      expect(recovery.invoice.fees).to contain_exactly(fee)
      expect(fee_snapshot(fee)).to eq(snapshot)
      expect(card.reload.next_billing_at).to eq(cursor)
    end
  end

  def fee_snapshot(fee)
    fee.reload
    [
      fee.attributes.except("invoice_id", "updated_at", "payment_status", "succeeded_at"),
      fee.applied_taxes.sole.attributes
    ]
  end
end
