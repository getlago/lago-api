# frozen_string_literal: true

require "rails_helper"

describe "Billing of an organization reactivated by CS" do
  include_context "with self-serve enabled"

  let(:organization) { create(:organization, webhook_url: nil, email_settings: []) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "USD") }
  let(:actor) { create(:user, cs_admin: true) }

  def deactivate_then_reactivate
    travel_to(Time.utc(2026, 1, 15, 12)) do
      Organizations::DeactivateService.call!(organization:, actor:, reason: "payment_overdue")
    end
    [Time.utc(2026, 2, 1, 1), Time.utc(2026, 3, 1, 1)].each { |date| travel_to(date) { run_clocks } }
    expect(customer.invoices.count).to eq(1)

    travel_to(Time.utc(2026, 3, 10, 14)) do
      Organizations::ReactivateService.call!(organization: organization.reload, actor:, note: "Paid")
      perform_all_enqueued_jobs
      run_clocks
    end
    expect(organization.reload.billing_on_hold?).to be(false)
    expect(customer.invoices.count).to eq(1)

    # The dates the clocks skipped are the ones reported to CS
    periods = Organizations::SkippedBillingPeriodsService.call!(organization:).periods
    expect(periods.map(&:billing_date)).to eq([Date.new(2026, 2, 1), Date.new(2026, 3, 1)])
  end

  context "with a subscription" do
    let(:plan) { create(:plan, organization:, interval: "monthly", amount_cents: 3100, amount_currency: "USD", pay_in_advance: false) }

    def run_clocks
      perform_billing
    end

    it "bills nothing for the pause, then the full next period" do
      travel_to(Time.utc(2025, 12, 1)) do
        create_subscription({external_customer_id: customer.external_id, external_id: "sub", plan_code: plan.code, billing_time: "calendar"})
      end
      travel_to(Time.utc(2026, 1, 1, 1)) { run_clocks }
      expect(customer.invoices.sole.total_amount_cents).to eq(3100)

      deactivate_then_reactivate

      travel_to(Time.utc(2026, 4, 1, 1)) { run_clocks }
      expect(customer.invoices.count).to eq(2)
      invoice = customer.invoices.order(:created_at).last
      expect(invoice.total_amount_cents).to eq(3100)
      expect(invoice.invoice_subscriptions.sole).to have_attributes(
        from_datetime: match_datetime(Time.utc(2026, 3, 1)), to_datetime: match_datetime(Time.utc(2026, 3, 31).end_of_day)
      )
    end
  end

  context "with a contract" do
    let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2025, 12, 1)) }
    let(:rate_card) do
      create(:rate_card, organization:, product: create(:product, :fixed, organization:), billing_timing: "arrears", currency: "USD", proration: true)
    end
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, units: 1, next_billing_at: Time.utc(2026, 1, 1),
        effective_date: Date.new(2025, 12, 1), billing_anchor_date: Date.new(2025, 12, 1))
    end

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2025, 12, 1), rate_properties: {"amount" => "31"})
      contract_rate_card
    end

    def run_clocks
      Clock::ScheduleBillingOperationsJob.perform_later
      perform_all_enqueued_jobs
    end

    it "bills nothing for the pause, then the full next period" do
      travel_to(Time.utc(2026, 1, 1, 1)) { run_clocks }
      expect(customer.invoices.sole.fees.sole.amount_cents).to eq(3100)

      deactivate_then_reactivate

      travel_to(Time.utc(2026, 4, 1, 1)) { run_clocks }
      expect(customer.invoices.count).to eq(2)
      expect(customer.invoices.order(:created_at).last.fees.sole.amount_cents).to eq(3100)
      expect(contract_rate_card.billing_operations.where.not(invoice_id: nil).order(:billing_at).last).to have_attributes(
        coverage_started_at: Time.utc(2026, 3, 1), coverage_ended_at: Time.utc(2026, 4, 1)
      )
    end
  end
end
