# frozen_string_literal: true

require "rails_helper"

# A rate card keeps the calendar it was created in: changing the customer's timezone after
# the first period was billed must neither skip the next period nor bill the past one again.
RSpec.describe "Contract billing after a customer timezone change", :premium do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "tz-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "tz-contract") }
  let(:card) { contract.applied_rate_cards.sole }
  let(:start_at) { Time.utc(2026, 11, 1) }
  let(:covered_until) { Time.utc(2026, 12, 1) }
  let(:next_end) { Time.utc(2027, 1, 1) }
  let(:customer_timezone) { "UTC" }
  let(:billing_timing) { "advance" }
  let(:billing_scope) { "cycle" }

  around do |example|
    travel_to(Time.utc(2026, 10, 31))
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "tz-customer", timezone: customer_timezone, currency: "USD"}.compact)
    api_call do
      post_with_token(organization, "/api/v2/products", {product: {name: "Product", code: "tz-product", product_type: "fixed"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "Card", code: "tz-card", product_code: "tz-product", currency: "USD",
        billing_timing:, proration: false,
        rates: [{
          code: "monthly", effective_from: start_at.iso8601, rate_model: "standard",
          billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {amount: "10"}
        }]
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Plan", code: "tz-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/tz-plan/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "tz-card", units: 1}
      })
    end
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        code: "tz-contract", external_id: "tz-contract", external_customer_id: customer.external_id,
        plan_code: "tz-plan", started_at: start_at.iso8601
      }})
    end
    if billing_scope == "segment"
      api_call do
        put_with_token(organization, "/api/v2/contracts/tz-contract/applied_rate_cards/tz-card", {
          applied_rate_card: {billing_scope:}
        })
      end
    end
    travel_to(start_at + 5.minutes) { perform_enqueued_jobs { Clock::ActivateContractsJob.perform_now } }
  end

  it "bills the next period once on the card's calendar after the customer moves to Asia/Tokyo" do
    first_operation = card.billing_operations.sole
    expect(first_operation).to have_attributes(coverage_started_at: start_at, coverage_ended_at: covered_until)
    expect(first_operation.processed_at).to be_present
    expect(card.reload.next_billing_at).to eq(covered_until)
    first_invoice_ids = Invoice.where(customer:).pluck(:id)
    expect(first_invoice_ids.size).to eq(1)
    snapshot = first_operation.attributes.slice("id", "coverage_started_at", "coverage_ended_at", "processed_at", "invoice_id")

    travel_to(Time.utc(2026, 11, 20)) do
      create_or_update_customer({external_id: "tz-customer", timezone: "Asia/Tokyo"})
    end
    expect(customer.reload.applicable_timezone).to eq("Asia/Tokyo")

    2.times do
      travel_to(covered_until + 5.minutes) do
        Clock::ScheduleBillingOperationsJob.perform_now
        perform_all_enqueued_jobs
        Clock::ProcessBillingOperationsJob.perform_now
        perform_all_enqueued_jobs
      end
    end

    new_invoices = Invoice.where(customer:).where.not(id: first_invoice_ids)
    expect(new_invoices.count).to eq(1)
    fees = new_invoices.sole.fees.where(fee_type: :product)
    expect(fees.pluck(:amount_cents)).to eq([1_000])
    renewal = card.billing_operations.where.not(id: first_operation.id).sole
    expect(renewal).to have_attributes(coverage_started_at: covered_until, coverage_ended_at: next_end)
    expect(renewal.segments.pluck(:started_at, :ended_at)).to eq([[covered_until, next_end]])
    expect(first_operation.reload.attributes.slice(*snapshot.keys)).to eq(snapshot)
    expect(card.reload.next_billing_at).to eq(next_end)
  end

  def bill_twice_at(time)
    2.times do
      travel_to(time) do
        Clock::ScheduleBillingOperationsJob.perform_now
        perform_all_enqueued_jobs
        Clock::ProcessBillingOperationsJob.perform_now
        perform_all_enqueued_jobs
      end
    end
  end

  shared_examples "a renewal billed once on the card calendar" do
    it "bills December once and keeps the saved November operation" do
      expect(card.billing_timezone).to eq("UTC")
      first_operation = card.billing_operations.sole
      expect(first_operation).to have_attributes(coverage_started_at: start_at, coverage_ended_at: covered_until)
      first_invoice_ids = Invoice.where(customer:).pluck(:id)
      expect(first_invoice_ids.size).to eq(1)
      snapshot = first_operation.attributes.slice("id", "coverage_started_at", "coverage_ended_at", "processed_at", "invoice_id")

      travel_to(Time.utc(2026, 11, 20)) { change_timezone }
      expect(customer.reload.applicable_timezone).to eq("America/New_York")
      expect(card.reload.billing_timezone).to eq("UTC")

      bill_twice_at(covered_until + 5.minutes)

      new_invoices = Invoice.where(customer:).where.not(id: first_invoice_ids)
      expect(new_invoices.count).to eq(1)
      expect(new_invoices.sole.fees.where(fee_type: :product).pluck(:amount_cents)).to eq([1_000])
      renewal = card.billing_operations.where.not(id: first_operation.id).sole
      expect(renewal).to have_attributes(coverage_started_at: covered_until, coverage_ended_at: next_end)
      expect(renewal.segments.pluck(:started_at, :ended_at)).to eq([[covered_until, next_end]])
      expect(first_operation.reload.attributes.slice(*snapshot.keys)).to eq(snapshot)
      expect(card.reload.next_billing_at).to eq(next_end)
    end
  end

  context "when the customer moves west to America/New_York" do
    def change_timezone
      create_or_update_customer({external_id: "tz-customer", timezone: "America/New_York"})
    end

    include_examples "a renewal billed once on the card calendar"
  end

  context "when the customer has no timezone and its billing entity moves to America/New_York" do
    let(:customer_timezone) { nil }

    def change_timezone
      api_call do
        put_with_token(organization, "/api/v1/billing_entities/#{customer.billing_entity.code}", {
          billing_entity: {timezone: "America/New_York"}
        })
      end
    end

    it "starts from a customer that inherits UTC from its billing entity" do
      expect(customer.timezone).to be_nil
      expect(customer.billing_entity.timezone).to eq("UTC")
    end

    include_examples "a renewal billed once on the card calendar"
  end

  context "with a segment-scope card" do
    let(:billing_scope) { "segment" }

    it "keeps the billed UTC renewal and snapshots the revised December cycle after the customer moves west" do
      expect(card.billing_scope).to eq("segment")
      november = card.billing_operations.completed.periodic.sole
      travel_to(Time.utc(2026, 11, 20)) do
        create_or_update_customer({external_id: "tz-customer", timezone: "America/New_York"})
      end
      expect(customer.reload.applicable_timezone).to eq("America/New_York")

      travel_to(covered_until + 5.minutes) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }
      renewal = card.billing_operations.completed.periodic.where.not(id: november.id).sole
      expect(renewal).to have_attributes(action_type: "renew_fixed_advance", billing_at: covered_until,
        target_cycle_started_at: covered_until, coverage_started_at: covered_until, coverage_ended_at: next_end)
      expect(renewal.invoice.fees.where(fee_type: :product).pluck(:amount_cents)).to eq([1_000])
      original_operation = renewal.attributes
      original_segments = renewal.segments.map(&:attributes)
      segment_fields = %i[started_at ended_at rate_card_rate_id]
      old_rate_id = card.rate_card.rates.find_by!(code: "monthly").id
      expect(renewal.segments.pluck(*segment_fields)).to eq([[covered_until, next_end, old_rate_id]])

      change_at = Time.utc(2026, 12, 15)
      travel_to(change_at - 1.day) do
        api_call do
          post_with_token(organization, "/api/v2/rate_cards/tz-card/rates", {rate: {
            code: "mid-december", effective_from: change_at.iso8601, rate_model: "standard",
            billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {amount: "20"}
          }})
        end
      end
      new_rate_id = card.rate_card.rates.find_by!(code: "mid-december").id
      reconciliation = card.billing_operations.pending.sole
      expect(reconciliation).to have_attributes(action_type: "reconcile_advance_coverage", reason: "rate_change",
        target_cycle_started_at: covered_until, coverage_started_at: covered_until, coverage_ended_at: next_end)
      expect(reconciliation.segments.pluck(*segment_fields)).to eq([
        [covered_until, change_at, old_rate_id],
        [change_at, next_end, new_rate_id]
      ])

      travel_to(change_at + 5.minutes) { clock_job { BillingOperations::ProcessJob.perform_now(customer.id) } }
      expect(customer.invoices.ids).to contain_exactly(november.invoice_id, renewal.invoice_id)
      expect(renewal.reload.attributes).to eq(original_operation)
      expect(renewal.segments.map(&:attributes)).to eq(original_segments)
    end
  end

  context "with an arrears card" do
    let(:billing_timing) { "arrears" }

    it "closes December once at its UTC end after the customer moves to Asia/Tokyo" do
      expect(card.billing_operations).to be_empty
      bill_twice_at(covered_until + 5.minutes)
      november = card.billing_operations.sole
      expect(november).to have_attributes(coverage_started_at: start_at, coverage_ended_at: covered_until)
      november_invoice_ids = Invoice.where(customer:).pluck(:id)
      expect(november_invoice_ids.size).to eq(1)
      expect(card.reload.next_billing_at).to eq(next_end)

      travel_to(Time.utc(2026, 12, 10)) do
        create_or_update_customer({external_id: "tz-customer", timezone: "Asia/Tokyo"})
      end
      expect(card.reload.billing_timezone).to eq("UTC")

      # December 31 15:00Z is the end of December in Tokyo: nothing closes there.
      bill_twice_at(Time.utc(2026, 12, 31, 20))
      expect(Invoice.where(customer:).pluck(:id)).to eq(november_invoice_ids)
      expect(card.billing_operations.sole).to eq(november)

      bill_twice_at(next_end + 5.minutes)

      new_invoices = Invoice.where(customer:).where.not(id: november_invoice_ids)
      expect(new_invoices.count).to eq(1)
      expect(new_invoices.sole.fees.where(fee_type: :product).pluck(:amount_cents)).to eq([1_000])
      december = card.billing_operations.where.not(id: november.id).sole
      expect(december).to have_attributes(coverage_started_at: covered_until, coverage_ended_at: next_end)
      expect(december.segments.pluck(:started_at, :ended_at)).to eq([[covered_until, next_end]])
      expect(card.reload.next_billing_at).to eq(Time.utc(2027, 2, 1))
    end
  end
end
