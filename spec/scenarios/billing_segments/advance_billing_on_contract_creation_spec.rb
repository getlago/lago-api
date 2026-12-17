# frozen_string_literal: true

require "rails_helper"

# A rate card billed in advance is due the moment the contract starts, so its
# invoice must not wait for the hourly producer. Everything between the create call and the
# invoice is real — the materializer, the calendar, the selection, the writer, the consumer.
describe "A contract billed in advance invoices on creation" do
  subject(:create_contract) do
    Contracts::CreateService.call(
      organization:,
      params: {
        external_customer_id: customer.external_id,
        external_id: "contract-advance",
        code: "initial",
        plan_code: catalog_plan.code,
        started_at:,
        **extra_params
      }
    )
  end

  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:product) { create(:product, :fixed, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:billing_timing) { "advance" }
  let(:started_at) { "2026-01-15T00:00:00Z" }
  let(:current_time) { Time.zone.parse("2026-01-15 09:41:00") }
  let(:extra_params) { {} }

  let(:rate_card) do
    create(:rate_card, organization:, product:, currency: "EUR", billing_timing:, proration: false)
  end

  before do
    stub_pdf_generation

    create(:rate_card_rate, organization:, rate_card:,
      effective_from: Time.zone.parse("2026-01-01 00:00:00"),
      rate_model: "standard", rate_properties: {"amount" => "10"},
      billing_interval_count: 1, billing_interval_unit: "month")

    create(:plan_rate_card, organization:, catalog_plan:, rate_card:, units: 5)
  end

  around { |example| travel_to(current_time) { example.run } }

  # Mirrors the hourly clocks: schedule the due operations, then process what is still pending.
  def run_billing_clocks
    perform_enqueued_jobs do
      Clock::ScheduleBillingOperationsJob.perform_now
      Clock::ProcessBillingOperationsJob.perform_now
    end
  end

  it "invoices the first period without waiting for the clock" do
    perform_enqueued_jobs { expect(create_contract).to be_success }

    invoice = Invoice.where(customer:).sole
    expect(invoice).to have_attributes(status: "finalized", currency: "EUR", total_amount_cents: 5_000)
    expect(invoice.billing_operations.sole).to have_attributes(processed_at: Time.current, customer_id: customer.id)
  end

  it "does not bill the period again on the next processing tick" do
    perform_enqueued_jobs { expect(create_contract).to be_success }
    counts = [BillingOperation.count, Invoice.count, Fee.count]

    travel 1.hour
    perform_enqueued_jobs { Clock::ProcessBillingOperationsJob.perform_now }

    expect([BillingOperation.count, Invoice.count, Fee.count]).to eq(counts)
  end

  # Arrears owes nothing until its first period closes, so the same trigger must produce no
  # invoice at all rather than billing a period that has not happened.
  context "when the rate card bills in arrears" do
    let(:billing_timing) { "arrears" }

    it "invoices nothing yet" do
      perform_enqueued_jobs { expect(create_contract).to be_success }

      expect(Invoice.where(customer:)).to be_empty
      expect(BillingOperation.where(customer:)).to be_empty
      expect(ContractRateCard.joins(:contract).where(contracts: {customer_id: customer.id}).sole.next_billing_at).to eq(Time.zone.parse("2026-02-15"))
    end
  end

  # A contract started in the past is billed when it is activated: its invoice is finalized
  # today, so it must be issued today, while its fee still covers the period from the start.
  context "when the contract is backdated" do
    let(:started_at) { "2026-12-01T00:00:00Z" }
    let(:current_time) { Time.zone.parse("2026-12-07 13:38:09") }
    let(:invoice) { customer.invoices.sole }

    def expect_december_invoice(issued_on:, due_on: issued_on)
      expect(invoice.reload).to have_attributes(
        status: "finalized",
        total_amount_cents: 5_000, # 5 units at 10 EUR
        issuing_date: issued_on,
        payment_due_date: due_on
      )
      expect(invoice.fees.sole).to have_attributes(
        amount_cents: 5_000,
        properties: hash_including(
          "from_datetime" => "2026-12-01T00:00:00.000000Z",
          "to_datetime" => "2026-12-31T23:59:59.999999Z"
        )
      )
    end

    it "issues the invoice on the finalization day" do
      perform_enqueued_jobs { expect(create_contract).to be_success }

      expect_december_invoice(issued_on: Date.new(2026, 12, 7))
    end

    context "with a three-day grace period", :premium do
      let(:customer) do
        create(:customer, organization:, timezone: "UTC", currency: "EUR", invoice_grace_period: 3,
          subscription_invoice_issuing_date_adjustment: "keep_anchor",
          payment_term: {term_type: "net", days: 30}, net_payment_term: 30)
      end

      before do
        api_call do
          post_with_token(organization, "/api/v2/contracts", {contract: {
            external_id: "contract-advance", code: "initial", external_customer_id: customer.external_id,
            plan_code: catalog_plan.code, started_at:
          }})
        end
      end

      it "projects from activation and issues on early manual finalization" do
        expect(invoice).to have_attributes(
          status: "draft", issuing_date: Date.new(2026, 12, 10), expected_finalization_date: Date.new(2026, 12, 10),
          payment_due_date: Date.new(2027, 1, 9) # Dec 10 + net 30
        )

        travel 1.day
        api_call { put_with_token(organization, "/api/v2/invoices/#{invoice.id}/finalize") }

        expect_december_invoice(issued_on: Date.new(2026, 12, 8), due_on: Date.new(2027, 1, 7)) # Dec 8 + net 30
      end

      it "waits for the grace period to expire before automatic finalization" do
        travel_to(Time.utc(2026, 12, 9, 23, 20))
        clock_job { Clock::FinalizeInvoicesJob.perform_now }
        expect(invoice.reload).to be_draft

        travel 1.hour
        clock_job { Clock::FinalizeInvoicesJob.perform_now }
        expect_december_invoice(issued_on: Date.new(2026, 12, 10), due_on: Date.new(2027, 1, 9)) # Dec 10 + net 30
      end
    end

    # Publishing activates the draft today, so its backdated invoice is finalized, and issued, today.
    context "when the contract is created as a draft then published" do
      let(:extra_params) { {status: "draft"} }

      it "issues the invoice on the publication day" do
        perform_enqueued_jobs { expect(create_contract).to be_success }
        expect(Invoice.where(customer:)).to be_empty

        contract = Contract.find_by(customer:, external_id: "contract-advance")
        perform_enqueued_jobs { expect(Contracts::PublishService.call(contract:)).to be_success }

        expect_december_invoice(issued_on: Date.new(2026, 12, 7))
      end
    end
  end

  # Past cycles are caught up by activation and the clocks on the same day: every one of them is
  # finalized today, so it is issued today while its fee keeps its own period.
  context "when the contract starts several cycles in the past" do
    let(:started_at) { "2026-10-01T00:00:00Z" }
    let(:current_time) { Time.zone.parse("2026-12-07 13:38:09") }

    it "issues every past-cycle invoice on the finalization day" do
      perform_enqueued_jobs { expect(create_contract).to be_success }

      # Activation bills the first cycle; the clocks catch up the rest. Bounded so a clock that never
      # drains its pending operations fails the example instead of hanging it.
      5.times do
        run_billing_clocks
        break if BillingOperation.pending.where(customer:).none?
      end
      expect(BillingOperation.pending.where(customer:)).to be_empty

      fees = Fee.joins(:invoice).where(invoices: {customer_id: customer.id})
      past_fees, current_fees = fees.partition do |fee|
        Time.zone.parse(fee.properties["from_datetime"]) < Time.zone.parse("2026-12-01")
      end

      expect(past_fees.map { |fee| [fee.properties["from_datetime"], fee.properties["to_datetime"], fee.amount_cents] })
        .to match_array([
          ["2026-10-01T00:00:00.000000Z", "2026-10-31T23:59:59.999999Z", 5_000], # 5 units at 10 EUR
          ["2026-11-01T00:00:00.000000Z", "2026-11-30T23:59:59.999999Z", 5_000]
        ])
      expect(past_fees.map(&:invoice)).to all(have_attributes(
        status: "finalized",
        total_amount_cents: 5_000,
        issuing_date: Date.new(2026, 12, 7),
        payment_due_date: Date.new(2026, 12, 7) # due on receipt (default payment term) of the finalization day
      ))

      # The current cycle is billed on the same day, so it is issued on the finalization day too.
      current_fee = current_fees.sole
      expect(current_fee.properties).to include(
        "from_datetime" => "2026-12-01T00:00:00.000000Z",
        "to_datetime" => "2026-12-31T23:59:59.999999Z"
      )
      expect(current_fee.invoice).to have_attributes(
        status: "finalized",
        total_amount_cents: 5_000,
        issuing_date: Date.new(2026, 12, 7),
        payment_due_date: Date.new(2026, 12, 7)
      )
    end
  end
end
