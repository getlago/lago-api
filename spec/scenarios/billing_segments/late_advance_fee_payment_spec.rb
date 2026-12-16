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
  let(:shortened_end) { Time.utc(2027, 1, 10) }
  let(:change_at) { Time.utc(2027, 1, 15) }
  let(:end_at) { Time.utc(2027, 2, 1) }
  let(:fee_api_version) { "v1" }
  let(:first_event_at) { start_at + 5.days }
  let(:periodic_operation) { card.billing_operations.periodic.sole }
  let(:recoveries) { card.billing_operations.late_payment }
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
    it "regroups a fee paid before a new rate shortened its segment" do
      fee = record_fee(at: first_event_at, units: 1)
      travel_to(first_event_at + 1.hour) { mark_paid(fee) }
      snapshot = fee_snapshot(fee)
      insert_intermediate_rate

      run_billing_at((billing_scope == "cycle") ? end_at : shortened_end)

      expect_paid_invoice(periodic_operation.invoice, fee, total: 120) # $1 plus 20% tax
      expect(fee_snapshot(fee)).to eq(snapshot)
      expect(recoveries).to be_empty
    end

    it "caps recovery at the new rate without changing the original fee" do
      fee = record_fee(at: first_event_at, units: 1)
      insert_intermediate_rate

      expect_shortened_recovery(fee)
    end

    it "caps recovery at termination without changing the original fee" do
      fee = record_fee(at: first_event_at, units: 1)
      travel_to(shortened_end) do
        api_call { delete_with_token(organization, "/api/v2/contracts/#{contract.external_id}") }
      end

      expect_shortened_recovery(fee)
    end

    context "when a pending rate is deleted between events" do
      let(:shorter) { record_fee(at: first_event_at, units: 1) }
      let(:longer) { record_fee(at: first_event_at + 2.days, units: 2) }

      before do
        shorter
        travel_to(first_event_at + 1.day) do
          pending_rate = rate_card.rates.find_by!(effective_from: change_at)
          api_call { delete_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{pending_rate.code}") }
        end
        longer
        run_billing_at(end_at)
      end

      it "keeps a longer fee off a shorter recovery even on the same day" do
        travel_to(end_at + 2.minutes) { mark_paid(shorter) }
        travel_to(end_at + 3.minutes) do
          mark_paid(longer)
          perform_all_enqueued_jobs
        end

        expect(recoveries.completed.order(:billing_at).pluck(:coverage_ended_at)).to eq([change_at, end_at])
        expect_paid_invoice(shorter.reload.invoice, shorter, total: 120) # $1 plus 20% tax
        expect_paid_invoice(longer.reload.invoice, longer, total: 240) # $2 plus 20% tax
      end

      %i[shorter longer].each do |first_paid|
        it "issues separate invoices across payment days with the #{first_paid} fee paid first" do
          first, second = (first_paid == :shorter) ? [shorter, longer] : [longer, shorter]
          travel_to(end_at + 2.minutes) { mark_paid(first) }
          travel_to(end_at + 1.day) do
            mark_paid(second)
            perform_all_enqueued_jobs
          end

          expect_paid_invoice(shorter.reload.invoice, shorter, total: 120) # $1 plus 20% tax
          expect_paid_invoice(longer.reload.invoice, longer, total: 240) # $2 plus 20% tax
          expect(first.invoice.issuing_date).to eq(Date.new(2027, 2, 1))
          expect(second.invoice.issuing_date).to eq(Date.new(2027, 2, 2))
          expect(recoveries.pending).to be_empty
        end
      end
    end

    it "keeps a later payment for the same window off an earlier recovery on the same day" do
      first = record_fee(at: first_event_at, units: 1)
      second = record_fee(at: first_event_at + 1.hour, units: 2)
      run_billing_at(first_regroup_at)
      travel_to(first_regroup_at + 2.minutes) { mark_paid(first) }
      travel_to(first_regroup_at + 3.minutes) do
        mark_paid(second)
        perform_all_enqueued_jobs
      end

      expect_paid_invoice(first.reload.invoice, first, total: 120) # $1 plus 20% tax
      expect_paid_invoice(second.reload.invoice, second, total: 240) # $2 plus 20% tax
      expect(recoveries.completed.order(:billing_at).pluck(:invoice_id)).to eq([first.invoice_id, second.invoice_id])
    end

    context "when the customer's day starts before midnight UTC" do
      let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo", currency: "USD") }

      it "separates payments for the same window across customer dates, even on retry" do
        first = record_fee(at: first_event_at, units: 1)
        second = record_fee(at: first_event_at + 1.hour, units: 2)
        run_billing_at(first_regroup_at)
        travel_to(end_at + 14.hours) { mark_paid(first) }
        travel_to(end_at + 15.hours) do
          mark_paid(second)
          mark_paid(first)
          perform_all_enqueued_jobs
        end

        expect(first.reload.invoice.issuing_date).to eq(Date.new(2027, 2, 1))
        expect(second.reload.invoice.issuing_date).to eq(Date.new(2027, 2, 2))
        expect(recoveries.completed.count).to eq(2)
      end
    end

    it "recovers a payment after the saved cutoff while periodic processing is pending" do
      regular = record_fee(at: first_event_at, units: 2)
      fee = record_fee(at: first_event_at + 1.hour, units: 1)
      expect(fee.properties).to include(
        "charges_from_datetime" => start_at.iso8601(6),
        "charges_to_datetime" => BillingSegment.inclusive_end(change_at).iso8601(6)
      )
      expect(card.reload.next_billing_at).to eq(first_regroup_at)
      travel_to(first_regroup_at) { mark_paid(regular) }

      travel_to(first_regroup_at + 1.minute) do
        Clock::ScheduleBillingOperationsJob.perform_now
        perform_all_enqueued_jobs(only: [BillingOperations::ScheduleJob])
        expect(periodic_operation).to have_attributes(coverage_ended_at: first_regroup_at, processed_at: nil)
        expect(periodic_operation.segments.first).to have_attributes(started_at: start_at, ended_at: change_at)
      end

      travel_to(first_regroup_at + 1.day) do
        mark_paid(fee)
        expect(recoveries.pending.sole.billing_at).to eq(Time.current)

        perform_all_enqueued_jobs
        expect_paid_invoice(periodic_operation.reload.invoice, regular, total: 240) # $2 plus 20% tax
        expect_paid_invoice(recoveries.completed.sole.invoice, fee, total: 120) # $1 plus 20% tax
        expect(fee.reload.invoice.issuing_date).to eq(Time.current.in_time_zone(customer.applicable_timezone).to_date)
        expect(customer.invoices).to contain_exactly(periodic_operation.invoice, fee.invoice)
      end
    end

    it "recovers only the late payment when processing runs before periodic scheduling" do
      regular = record_fee(at: first_event_at, units: 1)
      late = record_fee(at: first_event_at + 1.hour, units: 2)
      travel_to(first_regroup_at) { mark_paid(regular) }
      expect(card.billing_operations).to be_empty

      travel_to(first_regroup_at + 1.second) do
        mark_paid(late)
        expect(recoveries.pending.sole.billing_at).to eq(Time.current)
        perform_all_enqueued_jobs
        expect(card.billing_operations.periodic).to be_empty
        expect(card.reload.next_billing_at).to eq(first_regroup_at)
        expect(regular.reload.invoice_id).to be_nil
        expect_paid_invoice(recoveries.completed.sole.invoice, late, total: 240) # $2 plus 20% tax

        clock_job { Clock::ScheduleBillingOperationsJob.perform_now }
      end

      expect_paid_invoice(periodic_operation.invoice, regular, total: 120) # $1 plus 20% tax
      expect(customer.invoices.count).to eq(2)
    end

    it "recovers late fees on paid invoices without reopening the owner or moving the cursor" do
      first, second, third, pending, failed = (1..5).map do |units|
        record_fee(at: first_event_at + units.minutes, units:)
      end

      # Cover both a previously invoiced owner and a completed owner that had no paid fees.
      regular_fee = record_fee(at: first_event_at + 6.minutes, units: 6) if billing_scope == "cycle"
      travel_to(change_at + 1.day) { mark_paid(regular_fee) } if regular_fee
      expect(recoveries).to be_empty
      at_close = first_regroup_at + 5.minutes
      travel_to(at_close) do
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
        expect(recoveries.pending.count).to eq(2)
        expect(recoveries.pending).to all(have_attributes(
          target_cycle_started_at: start_at, billing_at: late_payment_at,
          coverage_started_at: start_at, coverage_ended_at: change_at
        ))
        recoveries.pending.each do |recovery|
          expect(recovery.segments.sole).to have_attributes(
            started_at: start_at, ended_at: change_at, rate_card_rate_id: first.rate_card_rate_id
          )
        end
        expect(first.reload.invoice_id).to be_nil
      end

      travel_to(late_payment_at + 1.minute) do
        mark_paid(first)
        expect(first.reload.succeeded_at).to eq(late_payment_at)
        expect(recoveries.pending.count).to eq(2)

        perform_all_enqueued_jobs
        invoice = first.reload.invoice
        expect(recoveries.completed.pluck(:invoice_id)).to match_array([invoice.id, nil])
        expect_paid_invoice(invoice, first, second, total: 360) # ($1 + $2) plus 20% tax
        expect(invoice).to have_attributes(fees_amount_cents: 300, taxes_amount_cents: 60)
        expect(fee_snapshot(first)).to eq(first_snapshot)
        expect([third, pending, failed, non_advance, other_window].map { |fee| fee.reload.invoice_id }).to all(be_nil)
      end

      travel_to(late_payment_at + 5.minutes) do
        mark_paid(third)
        expect(recoveries.pending.count).to eq(1)
        expect(enqueued_jobs(only: [BillingOperations::ProcessJob])).not_to be_empty
        queue_adapter.enqueued_jobs.reject! { |job| job[:job] == BillingOperations::ProcessJob }
        clock_job { Clock::ProcessBillingOperationsJob.perform_now }

        expect_paid_invoice(third.reload.invoice, third, total: 360) # $3 plus 20% tax
        expect(recoveries.completed.pluck(:invoice_id)).to match_array([first.invoice_id, nil, third.invoice_id])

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

    it "recovers a fee when a pending rate moves inside completed termination coverage" do
      fee = record_fee(at: first_event_at, units: 1)
      travel_to(shortened_end + 14.hours) do
        api_call { delete_with_token(organization, "/api/v2/contracts/#{contract.external_id}") }
      end
      expect(periodic_operation).to have_attributes(coverage_ended_at: shortened_end + 14.hours, processed_at: be_present)

      travel_to(shortened_end + 15.hours) do
        pending_rate = rate_card.rates.find_by!(effective_from: change_at)
        api_call do
          put_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{pending_rate.code}",
            {rate: {effective_from: (shortened_end + 12.hours).iso8601}})
        end
      end
      travel_to(end_at) do
        mark_paid(fee)
        perform_all_enqueued_jobs
      end

      expect_paid_invoice(fee.reload.invoice, fee, total: 120) # $1 plus 20% tax
      expect(recoveries.completed.sole.coverage_ended_at).to eq(shortened_end + 12.hours)
      expect(card.reload.next_billing_at).to be_nil
    end

    context "when the customer's cycle closes before the organization's day ends" do
      let(:organization) { super().tap { it.default_billing_entity.update!(timezone: "America/New_York") } }

      it "recovers fees on both sides of a rate change inside completed coverage" do
        original = record_fee(at: change_at + 1.day, units: 1)
        run_billing_at(end_at)
        insert_intermediate_rate(at: end_at + 30.minutes, effective_from: end_at - 1.hour)
        late = record_fee(at: end_at - 30.minutes, received_at: end_at + 1.hour, units: 1)
        expect(late.properties["charges_from_datetime"]).to eq((end_at - 1.hour).iso8601(6))
        cursor = card.reload.next_billing_at

        travel_to(end_at + 1.day) do
          mark_paid(original)
          mark_paid(late)
          perform_all_enqueued_jobs
        end

        expect_paid_invoice(original.reload.invoice, original, total: 240) # $2 plus 20% tax
        expect_paid_invoice(late.reload.invoice, late, total: 360) # $3 plus 20% tax
        expect(card.reload.next_billing_at).to eq(cursor)
      end

      it "keeps a later payment off an earlier recovery queued before the rate change" do
        original = record_fee(at: change_at + 1.day, units: 1)
        run_billing_at(end_at)
        travel_to(end_at + 10.minutes) { mark_paid(original) }
        queue_adapter.enqueued_jobs.reject! { |job| job[:job] == BillingOperations::ProcessJob }
        insert_intermediate_rate(at: end_at + 30.minutes, effective_from: end_at - 1.hour)
        late = record_fee(at: end_at - 30.minutes, received_at: end_at + 1.hour, units: 1)

        travel_to(end_at + 1.day) do
          mark_paid(late)
          expect(recoveries.pending.count).to eq(2)
          perform_all_enqueued_jobs
        end

        expect(original.reload.invoice.issuing_date).to eq(Date.new(2027, 2, 1))
        expect(late.reload.invoice.issuing_date).to eq(Date.new(2027, 2, 2))
        expect(recoveries.completed.pluck(:invoice_id)).to match_array([original.invoice_id, late.invoice_id])
      end
    end

    it "leaves the fee starting at the recovery end for its own open segment" do
      earlier = record_fee(at: first_event_at, units: 1)
      insert_intermediate_rate
      run_billing_at(shortened_end)
      later = record_fee(at: shortened_end + 1.day, units: 2)

      travel_to(shortened_end + 2.days) do
        mark_paid(later)
        mark_paid(earlier)
        perform_all_enqueued_jobs
      end

      expect_paid_invoice(recoveries.completed.sole.invoice, earlier, total: 120) # $1 plus 20% tax
      expect(later.reload.invoice_id).to be_nil
      expect(card.reload.next_billing_at).to eq(change_at)

      run_billing_at(change_at)
      expect_paid_invoice(later.reload.invoice, later, total: 720) # 2 units at $3 plus 20% tax
      expect(customer.invoices.count).to eq(2)
    end
  end

  def insert_intermediate_rate(at: first_event_at + 1.day, effective_from: shortened_end)
    travel_to(at) do
      api_call do
        post_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates", {rate: {
          code: "intermediate", effective_from: effective_from.iso8601, rate_model: "standard",
          billing_interval_unit: "month", rate_properties: {amount: "3"}
        }})
      end
    end
  end

  def run_billing_at(boundary)
    travel_to(boundary + 1.minute) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }
  end

  def expect_paid_invoice(invoice, *fees, total:)
    expect(invoice).to have_attributes(invoice_type: "advance_charges", status: "finalized",
      payment_status: "succeeded", total_amount_cents: total)
    expect(invoice&.fees).to match_array(fees)
  end

  def record_fee(at:, units:, received_at: at)
    transaction_id = SecureRandom.uuid
    travel_to(received_at) do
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

  def expect_shortened_recovery(fee)
    run_billing_at(end_at)
    owner = card.billing_operations.periodic.completed.find_by!(coverage_started_at: start_at)
    expect(owner.segments.first.ended_at).to eq(shortened_end)
    cursor = card.reload.next_billing_at
    snapshot = fee_snapshot(fee)

    travel_to(end_at + 1.day) do
      mark_paid(fee)
      expect { mark_paid(fee) }.not_to change(recoveries, :count)
      perform_all_enqueued_jobs

      recovery = recoveries.completed.sole
      expect(recovery).to have_attributes(coverage_started_at: start_at, coverage_ended_at: shortened_end, billing_at: Time.current)
      expect(recovery.segments.sole).to have_attributes(started_at: start_at, ended_at: shortened_end)
      expect(recovery.invoice).to eq(customer.invoices.sole)
      expect_paid_invoice(recovery.invoice, fee, total: 120) # $1 plus 20% tax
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
