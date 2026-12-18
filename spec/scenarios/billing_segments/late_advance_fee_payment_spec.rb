# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Late payments for standalone advance fees across a rate change" do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog late_payment_recovery], webhook_url: nil) }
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

  shared_examples "periodic regroup after a shortened segment" do
    it "regroups a fee paid before a new rate shortened its segment" do
      fee = record_fee(at: first_event_at, units: 1)
      travel_to(first_event_at + 1.hour) { mark_paid(fee) }
      snapshot = fee_snapshot(fee)
      insert_intermediate_rate

      expect(card.reload.next_billing_at).to eq(shortened_regroup_at)
      run_billing_at(shortened_regroup_at)

      expect_paid_invoice(periodic_operation.invoice, fee, total: 120) # $1 plus 20% tax
      expect(periodic_operation.segments.first.ended_at).to eq(shortened_end)
      expect(fee_snapshot(fee)).to eq(snapshot)
      expect(recoveries).to be_empty
    end
  end

  context "with cycle billing" do
    let(:billing_scope) { "cycle" }
    let(:first_regroup_at) { end_at }
    let(:shortened_regroup_at) { end_at }

    include_examples "periodic regroup after a shortened segment"

    context "without the late-payment rollout flag" do
      let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }

      it "keeps the segment-end cutoff for periodic regrouping" do
        on_time = record_fee(at: first_event_at, units: 1)
        after_segment = record_fee(at: first_event_at + 1.hour, units: 2)
        travel_to(first_event_at + 2.hours) { mark_paid(on_time) }
        travel_to(change_at + 1.day) { mark_paid(after_segment) }
        run_billing_at(end_at)

        expect_paid_invoice(periodic_operation.invoice, on_time, total: 120) # $1 plus 20% tax
        expect(after_segment.reload).to have_attributes(payment_status: "succeeded", invoice_id: nil)
        expect(recoveries).to be_empty
      end
    end

    it "recovers through the new rate boundary without repricing the fee or changing the closed cycle" do
      fee = record_fee(at: first_event_at, units: 1)
      regular = record_fee(at: first_event_at + 1.hour, units: 2)
      snapshot = fee_snapshot(fee)
      expect(fee.properties).to include(
        "charges_from_datetime" => start_at.iso8601(6),
        "charges_to_datetime" => BillingSegment.inclusive_end(change_at).iso8601(6)
      )
      insert_intermediate_rate
      travel_to(change_at + 1.day) { mark_paid(regular) } # Still before the cycle cutoff.
      run_billing_at(end_at)

      owner = periodic_operation
      original_invoice = owner.invoice
      expect_paid_invoice(original_invoice, regular, total: 240) # $2 plus 20% tax
      original_invoice_attributes = original_invoice.attributes
      original_operation_attributes = owner.attributes
      expect(card.reload.next_billing_at).to eq(end_at + 1.month)

      paid_at = end_at + 1.day
      travel_to(paid_at) do
        mark_paid(fee)
        perform_all_enqueued_jobs
      end

      recovery = recoveries.completed.sole
      expect(recovery).to have_attributes(coverage_started_at: start_at, coverage_ended_at: shortened_end, billing_at: paid_at)
      expect(recovery.segments.sole).to have_attributes(started_at: start_at, ended_at: shortened_end)
      expect_paid_invoice(recovery.invoice, fee, total: 120) # $1 plus 20% tax
      expect(recovery.invoice).to have_attributes(fees_amount_cents: 100, taxes_amount_cents: 20)
      expect(fee_snapshot(fee)).to eq(snapshot)
      expect(owner.reload.attributes).to eq(original_operation_attributes)
      expect(original_invoice.reload.attributes).to eq(original_invoice_attributes)
      expect(original_invoice.fees).to eq([regular])
      expect(card.reload.next_billing_at).to eq(end_at + 1.month)
    end

    it "recovers each fee's original end when a pending rate was deleted between events" do
      shorter = record_fee(at: first_event_at, units: 1)
      travel_to(first_event_at + 1.day) do
        pending_rate = rate_card.rates.find_by!(effective_from: change_at)
        api_call { delete_with_token(organization, "/api/v2/rate_cards/#{rate_card.code}/rates/#{pending_rate.code}") }
      end
      longer = record_fee(at: first_event_at + 2.days, units: 2)
      run_billing_at(end_at)

      travel_to(end_at + 2.minutes) { mark_paid(shorter) }
      travel_to(end_at + 3.minutes) do
        mark_paid(longer)
        perform_all_enqueued_jobs
      end

      expect(recoveries.completed.order(:billing_at).pluck(:coverage_ended_at)).to eq([change_at, end_at])
      expect_paid_invoice(shorter.reload.invoice, shorter, total: 120) # $1 plus 20% tax
      expect_paid_invoice(longer.reload.invoice, longer, total: 240) # $2 plus 20% tax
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

        expect(first.reload.succeeded_at).to eq(end_at + 14.hours)
        expect(first.invoice.issuing_date).to eq(Date.new(2027, 2, 1))
        expect(second.reload.invoice.issuing_date).to eq(Date.new(2027, 2, 2))
        expect(recoveries.completed.count).to eq(2)
      end
    end

    it "recovers a payment after the saved cutoff while periodic processing is pending" do
      regular = record_fee(at: first_event_at, units: 2)
      fee = record_fee(at: first_event_at + 1.hour, units: 1)
      travel_to(first_regroup_at) { mark_paid(regular) }

      travel_to(first_regroup_at + 1.minute) do
        Clock::ScheduleBillingOperationsJob.perform_now
        perform_all_enqueued_jobs(only: [BillingOperations::ScheduleJob])
        expect(periodic_operation).to have_attributes(billing_at: first_regroup_at, processed_at: nil)
      end

      travel_to(first_regroup_at + 1.day) do
        mark_paid(fee)
        expect(recoveries.pending.sole.billing_at).to eq(Time.current)

        perform_all_enqueued_jobs
        expect_paid_invoice(periodic_operation.reload.invoice, regular, total: 240) # $2 plus 20% tax
        expect_paid_invoice(recoveries.completed.sole.invoice, fee, total: 120) # $1 plus 20% tax
        expect(customer.invoices).to contain_exactly(periodic_operation.invoice, recoveries.completed.sole.invoice)
      end
    end
  end

  context "with segment billing" do
    let(:billing_scope) { "segment" }
    let(:first_regroup_at) { change_at }
    let(:shortened_regroup_at) { shortened_end }
    let(:fee_api_version) { "v2" }

    include_examples "periodic regroup after a shortened segment"

    it "keeps payments one second apart for the same window on separate invoices" do
      first = record_fee(at: first_event_at, units: 1)
      second = record_fee(at: first_event_at + 1.hour, units: 2)
      run_billing_at(first_regroup_at)
      first_paid_at = first_regroup_at + 2.minutes
      second_paid_at = first_paid_at + 1.second
      travel_to(first_paid_at) { mark_paid(first) }
      travel_to(second_paid_at) do
        mark_paid(second)
        perform_all_enqueued_jobs
      end

      expect_paid_invoice(first.reload.invoice, first, total: 120) # $1 plus 20% tax
      expect_paid_invoice(second.reload.invoice, second, total: 240) # $2 plus 20% tax
      expect(recoveries.completed.order(:billing_at).pluck(:billing_at, :invoice_id)).to eq(
        [[first_paid_at, first.invoice_id], [second_paid_at, second.invoice_id]]
      )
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

    it "recovers a saved late payment on the hourly clock even after the rollout flag is disabled" do
      fee = record_fee(at: first_event_at, units: 1)
      run_billing_at(first_regroup_at)
      expect(periodic_operation).to have_attributes(processed_at: be_present, invoice_id: nil)

      travel_to(first_regroup_at + 1.day) do
        mark_paid(fee)
        expect(enqueued_jobs(only: [BillingOperations::ProcessJob])).not_to be_empty
        queue_adapter.enqueued_jobs.reject! { |job| job[:job] == BillingOperations::ProcessJob }
        organization.disable_feature_flag!(:late_payment_recovery)
        clock_job { Clock::ProcessBillingOperationsJob.perform_now }

        expect_paid_invoice(recoveries.completed.sole.invoice, fee, total: 120) # $1 plus 20% tax
        expect { clock_job { Clock::ProcessBillingOperationsJob.perform_now } }.not_to change { customer.invoices.count }
        expect(periodic_operation.reload.invoice_id).to be_nil
        expect(card.reload.next_billing_at).to eq(end_at)
      end
    end

    it "caps recovery at termination without changing the original fee" do
      fee = record_fee(at: first_event_at, units: 1)
      snapshot = fee_snapshot(fee)
      travel_to(shortened_end) do
        api_call { delete_with_token(organization, "/api/v2/contracts/#{contract.external_id}") }
      end
      expect(periodic_operation).to have_attributes(coverage_ended_at: shortened_end, processed_at: be_present)
      expect(periodic_operation.segments.sole.ended_at).to eq(shortened_end)

      travel_to(end_at + 1.day) do
        mark_paid(fee)
        perform_all_enqueued_jobs
      end

      recovery = recoveries.completed.sole
      expect(recovery).to have_attributes(coverage_started_at: start_at, coverage_ended_at: shortened_end)
      expect_paid_invoice(recovery.invoice, fee, total: 120) # $1 plus 20% tax
      expect(fee_snapshot(fee)).to eq(snapshot)
      expect(card.reload.next_billing_at).to be_nil
    end

    context "when the contract changes billing entity between events" do
      include GraphQLHelper

      let(:membership) { create(:membership, organization:) }
      let(:new_entity) { create(:billing_entity, organization:) }

      it "recovers simultaneous payments on separate invoices from the original entities" do
        first = record_fee(at: first_event_at, units: 1)
        travel_to(first_event_at + 1.hour) do
          response = execute_graphql(
            current_user: membership.user, current_organization: organization, permissions: "contracts:update",
            query: "mutation($input: UpdateContractInput!) { updateContract(input: $input) { billingEntityId } }",
            variables: {input: {id: contract.id, billingEntityId: new_entity.id}}
          )
          expect(response.dig("data", "updateContract", "billingEntityId")).to eq(new_entity.id)
        end
        second = record_fee(at: first_event_at + 1.day, units: 2)
        run_billing_at(first_regroup_at)

        travel_to(first_regroup_at + 1.day) do
          mark_paid(first)
          mark_paid(second)
          perform_all_enqueued_jobs
        end

        expect(first.reload.invoice.billing_entity_id).to eq(customer.billing_entity_id)
        expect(second.reload.invoice.billing_entity_id).to eq(new_entity.id)
        expect(first.invoice.fees).to eq([first])
        expect(second.invoice.fees).to eq([second])
        expect(recoveries.completed.pluck(:invoice_id)).to match_array([first.invoice_id, second.invoice_id])
      end
    end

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

  def fee_snapshot(fee)
    fee.reload
    [
      fee.attributes.except("invoice_id", "updated_at", "payment_status", "succeeded_at"),
      fee.applied_taxes.sole.attributes
    ]
  end
end
