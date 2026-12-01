# frozen_string_literal: true

require "rails_helper"

describe "Daily contract billing after a scheduling outage" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "daily-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "daily-contract") }
  let(:card) { contract.applied_rate_cards.sole }
  let(:started_at) { Time.utc(2026, 10, 31) }
  let(:first_tick) { Time.utc(2026, 11, 1, 0, 5) }
  let(:catchup_tick) { Time.utc(2026, 11, 19, 0, 5) }
  let(:rates) do
    [{
      code: "daily-rate", effective_from: started_at.iso8601, rate_model: "standard",
      billing_interval_count: 1, billing_interval_unit: "day", rate_properties: {amount: "10"}
    }]
  end
  let(:rate_phases) { [{code: "default", position: 1, billing_interval_cycle_count: nil}] }

  around do |example|
    travel_to(Time.utc(2026, 10, 30))
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "daily-customer", timezone: "UTC", currency: "USD"})

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: "Daily fixed", code: "daily-product", product_type: "fixed"
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "Daily arrears", code: "daily-card", product_code: "daily-product", currency: "USD",
        billing_timing: "arrears", proration: false,
        rates:
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Daily plan", code: "daily-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/daily-plan/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "daily-card", units: 1, rate_phases:}
      })
    end
    travel_to(started_at + 5.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          code: "daily-contract", external_id: "daily-contract", external_customer_id: "daily-customer", plan_code: "daily-plan",
          started_at: started_at.iso8601
        }})
      end
    end
  end

  it "persists the missing daily operations without processing or duplicating them" do
    travel_to(first_tick) do
      perform_enqueued_jobs { Clock::ScheduleBillingOperationsJob.perform_now }
    end

    invoice = Invoice.where(customer:).sole
    completed = card.billing_operations.completed.sole
    fee_ids = invoice.fees.order(:id).pluck(:id)
    expect(invoice).to have_attributes(status: "finalized", total_amount_cents: 1_000) # 1 unit * $10 per day.
    expect(fee_ids.size).to eq(1)
    expect(completed).to have_attributes(
      billing_at: Time.utc(2026, 11, 1), target_cycle_started_at: started_at,
      processed_at: first_tick, invoice_id: invoice.id
    )
    expect(card.reload.next_billing_at).to eq(Time.utc(2026, 11, 2))

    travel_to(catchup_tick) do
      Clock::ScheduleBillingOperationsJob.perform_now
      perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob])

      pending = card.billing_operations.pending.order(:billing_at).to_a
      pending_ids = pending.map(&:id)
      expect(pending.map(&:billing_at)).to eq((2..19).map { Time.utc(2026, 11, it) })
      expect(pending.map(&:target_cycle_started_at)).to eq((1..18).map { Time.utc(2026, 11, it) })
      expect(pending.map(&:reason).uniq).to eq(["periodic_continuation"])
      expect(pending.map(&:processed_at).uniq).to eq([nil])
      expect(card.billing_operations.where(billing_at: Time.utc(2026, 11, 20)..)).to be_empty
      expect(completed.reload).to have_attributes(processed_at: first_tick, invoice_id: invoice.id)
      expect(Invoice.where(customer:).pluck(:id)).to eq([invoice.id])
      expect(invoice.reload.fees.order(:id).pluck(:id)).to eq(fee_ids)
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 11, 2))

      Clock::ScheduleBillingOperationsJob.perform_now
      perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob])

      expect(card.billing_operations.pending.order(:billing_at).pluck(:id)).to eq(pending_ids)
      expect(card.billing_operations.count).to eq(19)
      expect(Invoice.where(customer:).pluck(:id)).to eq([invoice.id])
      expect(invoice.reload.fees.order(:id).pluck(:id)).to eq(fee_ids)
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 11, 2))
    end
  end

  context "when workers resume after three missed daily periods" do
    let(:catchup_tick) { Time.utc(2026, 11, 4, 0, 5) }

    it "invoices every missed period once without waiting for another clock tick" do
      travel_to(first_tick) { perform_enqueued_jobs { Clock::ScheduleBillingOperationsJob.perform_now } }
      original_invoice = Invoice.where(customer:).sole
      original_fees = original_invoice.fees.map(&:attributes)

      travel_to(catchup_tick) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }

      operations = card.billing_operations.completed.order(:billing_at).to_a
      expect(operations.map(&:billing_at)).to eq((1..4).map { Time.utc(2026, 11, it) })
      expect(operations.map(&:processed_at)).to eq([first_tick, catchup_tick, catchup_tick, catchup_tick])
      expect(Invoice.where(customer:).count).to eq(4)
      operations.each_with_index do |operation, index|
        coverage_start = started_at + index.days
        expect(operation.target_cycle_started_at).to eq(coverage_start)
        expect(operation.invoice).to have_attributes(status: "finalized", total_amount_cents: 1_000) # 1 unit * $10 per day.
        expect(operation.invoice.fees.sole.properties).to include(
          "from_datetime" => coverage_start.iso8601(6),
          "to_datetime" => BillingSegment.inclusive_end(coverage_start + 1.day).iso8601(6)
        )
      end
      expect(original_invoice.reload.fees.map(&:attributes)).to eq(original_fees)
      expect(card.billing_operations.pending).to be_empty
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 11, 5))

      travel_to(catchup_tick) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }

      expect(card.billing_operations.completed.order(:billing_at).pluck(:id)).to eq(operations.map(&:id))
      expect(Invoice.where(customer:).count).to eq(4)
    end
  end

  context "when the backlog crosses a price and cadence change" do
    let(:catchup_tick) { Time.utc(2026, 11, 6, 0, 5) }
    let(:rates) do
      super() + [{
        code: "two-day-rate", effective_from: Time.utc(2026, 11, 2).iso8601, rate_model: "standard",
        billing_interval_count: 2, billing_interval_unit: "day", rate_properties: {amount: "20"}
      }]
    end

    it "bills the historical price and coverage of each missed period" do
      travel_to(first_tick) { perform_enqueued_jobs { Clock::ScheduleBillingOperationsJob.perform_now } }
      travel_to(catchup_tick) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }

      operations = card.billing_operations.completed.order(:billing_at).to_a
      expect(operations.map(&:billing_at)).to eq([1, 2, 4, 6].map { Time.utc(2026, 11, it) })
      expect(operations.map(&:target_cycle_started_at)).to eq([started_at, *[1, 2, 4].map { Time.utc(2026, 11, it) }])
      expect(operations.map { it.invoice.total_amount_cents }).to eq([1_000, 1_000, 2_000, 2_000]) # One unit at $10/day, then $20/two days.
      expect(Invoice.where(customer:).count).to eq(4)
      operations.each do |operation|
        fee = operation.invoice.fees.sole
        expected_rate = (operation.target_cycle_started_at < Time.utc(2026, 11, 2)) ? "daily-rate" : "two-day-rate"
        expect(fee.rate_card_rate.code).to eq(expected_rate)
        expect(fee.properties).to include(
          "from_datetime" => operation.target_cycle_started_at.iso8601(6),
          "to_datetime" => BillingSegment.inclusive_end(operation.billing_at).iso8601(6)
        )
      end
      expect(card.billing_operations.pending).to be_empty
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 11, 8))
    end
  end

  context "when the backlog crosses a phase change" do
    let(:catchup_tick) { Time.utc(2026, 11, 4, 0, 5) }
    let(:rate_phases) do
      [
        {code: "intro", position: 1, billing_interval_cycle_count: 3,
         rate_override: {rate_model: "standard", rate_properties: {amount: "5"}}},
        {code: "standard", position: 2, billing_interval_cycle_count: nil}
      ]
    end

    it "uses the phase of each missed period instead of the phase at recovery" do
      travel_to(first_tick) { perform_enqueued_jobs { Clock::ScheduleBillingOperationsJob.perform_now } }
      travel_to(catchup_tick) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }

      operations = card.billing_operations.completed.order(:billing_at).to_a
      expect(operations.map(&:billing_at)).to eq((1..4).map { Time.utc(2026, 11, it) })
      expect(operations.map(&:target_cycle_started_at)).to eq((0..3).map { started_at + it.days })
      expect(operations.map { it.invoice.total_amount_cents }).to eq([500, 500, 500, 1_000]) # Three $5 intro cycles, then the $10 base rate.
      operations.each do |operation|
        expect(operation.invoice.fees.sole.properties).to include(
          "from_datetime" => operation.target_cycle_started_at.iso8601(6),
          "to_datetime" => BillingSegment.inclusive_end(operation.billing_at).iso8601(6)
        )
      end
      expect(card.billing_operations.pending).to be_empty
      expect(card.reload.next_billing_at).to eq(Time.utc(2026, 11, 5))
    end
  end
end
