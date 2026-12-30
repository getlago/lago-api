# frozen_string_literal: true

require "rails_helper"

# Unless a scenario says otherwise, the organization is deactivated on January 15 and reactivated on March 10, so the
# billing dates of February 1 and March 1 are skipped.
describe "Billing of an organization reactivated by CS" do
  include_context "with self-serve enabled"

  let(:organization) { create(:organization, webhook_url: nil, email_settings: [], feature_flags: ["product_catalog"]) }
  let(:customer) { create(:customer, organization:, timezone:, currency: "USD", invoice_grace_period:) }
  let(:timezone) { "UTC" }
  let(:invoice_grace_period) { 0 }
  let(:actor) { create(:user, cs_admin: true) }
  let(:deactivated_at) { Time.utc(2026, 1, 15, 12) }
  let(:reactivated_at) { Time.utc(2026, 3, 10, 14) }

  def deactivate(at: deactivated_at)
    travel_to(at) { Organizations::DeactivateService.call!(organization: organization.reload, actor:, reason: "payment_overdue") }
  end

  def reactivate(at: reactivated_at)
    travel_to(at) do
      Organizations::ReactivateService.call!(organization: organization.reload, actor:, note: "Paid")
      perform_all_enqueued_jobs
      run_clocks
    end
    expect(organization.reload.billing_on_hold?).to be(false)
  end

  def run_clocks_on(*dates)
    dates.each { |date| travel_to(date.in_time_zone(timezone) + 1.hour) { run_clocks } }
  end

  # Checks that nothing is billed from the deactivation to the end of the reactivation day.
  def pause_billing(skipped_dates: %w[2026-02-01 2026-03-01])
    deactivate
    expect do
      run_clocks_on(*skipped_dates)
      reactivate
    end.not_to change { customer.invoices.count }
  end

  # The issuing day and total of each invoice.
  def billed
    customer.invoices.order(:created_at, :id).map { [it.created_at.in_time_zone(timezone).to_date.iso8601, it.total_amount_cents] }
  end

  context "with a subscription" do
    let(:plan) { create_monthly_plan(3100) }
    let(:pay_in_advance) { false }
    let(:trial_period) { nil }
    let(:subscription) { customer.subscriptions.order(:created_at).first }

    def create_monthly_plan(amount_cents, **attributes)
      create(:plan, organization:, interval: "monthly", amount_cents:, amount_currency: "USD", pay_in_advance:, trial_period:, **attributes)
    end

    def subscribe(at:, to: plan, **params)
      travel_to(at) do
        create_subscription({external_customer_id: customer.external_id, external_id: "sub", plan_code: to.code, billing_time: "calendar"}.merge(params))
      end
    end

    def run_clocks
      clock_job do
        Clock::ActivateSubscriptionsJob.perform_later
        Clock::TerminateEndedSubscriptionsJob.perform_later
      end
      perform_billing
    end

    context "when paid in arrears" do
      before do
        subscribe(at: Time.utc(2025, 12, 1, 12))
        run_clocks_on("2026-01-01")
      end

      it "bills nothing for the pause, then the full next period" do
        pause_billing
        run_clocks_on("2026-04-01")

        expect(billed).to eq([["2026-01-01", 3100], ["2026-04-01", 3100]])
        expect(customer.invoices.order(:created_at).last.invoice_subscriptions.sole).to have_attributes(
          from_datetime: match_datetime(Time.utc(2026, 3, 1)), to_datetime: match_datetime(Time.utc(2026, 3, 31).end_of_day)
        )
      end

      it "bills only the days used in the current period when it is terminated after the reactivation" do
        pause_billing
        travel_to(Time.utc(2026, 3, 20, 10)) { terminate_subscription(subscription) }

        # 100 cents a day, from March 1 to 20.
        expect(billed).to eq([["2026-01-01", 3100], ["2026-03-20", 2000]])
      end

      context "when no billing date falls in the pause" do
        let(:reactivated_at) { Time.utc(2026, 1, 20, 14) }

        it "bills as usual" do
          pause_billing(skipped_dates: ["2026-01-18"])
          run_clocks_on("2026-02-01")
          expect(billed).to eq([["2026-01-01", 3100], ["2026-02-01", 3100]])
        end
      end

      context "when it is reactivated on a billing day" do
        let(:reactivated_at) { Time.utc(2026, 3, 1, 9) }

        it "skips that day" do
          pause_billing(skipped_dates: ["2026-02-01"])
          run_clocks_on("2026-03-02", "2026-04-01")
          expect(billed).to eq([["2026-01-01", 3100], ["2026-04-01", 3100]])
        end
      end

      context "when it is reactivated the evening before a billing day of the customer" do
        let(:timezone) { "America/Los_Angeles" }
        # February 28, 19:00 in Los Angeles.
        let(:reactivated_at) { Time.utc(2026, 3, 1, 3) }

        it "bills that day" do
          pause_billing(skipped_dates: ["2026-02-01"])
          run_clocks_on("2026-03-01")
          expect(billed).to eq([["2026-01-01", 3100], ["2026-03-01", 3100]])
        end
      end

      it "bills the dates between two pauses" do
        deactivate
        run_clocks_on("2026-02-01")
        reactivate(at: Time.utc(2026, 2, 10))
        run_clocks_on("2026-03-01")
        deactivate(at: Time.utc(2026, 3, 15))
        run_clocks_on("2026-04-01")
        reactivate(at: Time.utc(2026, 4, 10))
        run_clocks_on("2026-05-01")

        expect(billed).to eq([["2026-01-01", 3100], ["2026-03-01", 3100], ["2026-05-01", 3100]])
      end
    end

    it "bills an anniversary subscription on its next anniversary" do
      subscribe(at: Time.utc(2025, 12, 20), billing_time: "anniversary")
      deactivate
      run_clocks_on("2026-01-20", "2026-02-20")
      reactivate
      run_clocks_on("2026-03-20")
      expect(billed).to eq([["2026-03-20", 3100]])
    end

    context "with a yearly plan whose billing date falls in a short pause" do
      let(:plan) { create(:plan, organization:, interval: "yearly", amount_cents: 36_500, amount_currency: "USD", pay_in_advance: false) }
      let(:deactivated_at) { Time.utc(2025, 12, 28) }
      let(:reactivated_at) { Time.utc(2026, 1, 3) }

      before { subscribe(at: Time.utc(2025, 1, 1)) }

      it "skips the whole year" do
        pause_billing(skipped_dates: ["2026-01-01"])
        run_clocks_on("2026-02-01", "2027-01-01")
        expect(billed).to eq([["2027-01-01", 36_500]])
      end

      it "still applies the downgrade due on that date" do
        new_plan = create(:plan, organization:, interval: "yearly", amount_cents: 3650, amount_currency: "USD", pay_in_advance: false)
        subscribe(at: Time.utc(2025, 12, 1), to: new_plan)
        pause_billing(skipped_dates: ["2026-01-01"])
        run_clocks_on("2027-01-01")
        expect(billed).to eq([["2027-01-01", 3650]])
      end
    end

    context "with a draft invoice" do
      let(:invoice_grace_period) { 20 }

      it "finalizes it after the reactivation" do
        subscribe(at: Time.utc(2025, 12, 1))
        run_clocks_on("2026-01-01")
        deactivate
        travel_to(Time.utc(2026, 1, 25)) { perform_finalize_refresh }
        expect(customer.invoices.sole).to be_draft

        reactivate
        travel_to(reactivated_at + 1.hour) { perform_finalize_refresh }
        expect(customer.invoices.sole).to be_finalized
        expect(customer.invoices.sole.total_amount_cents).to eq(3100)
      end
    end

    context "when paid in advance" do
      let(:pay_in_advance) { true }

      it "bills the next period in full" do
        subscribe(at: Time.utc(2025, 12, 1))
        run_clocks_on("2026-01-01")
        pause_billing
        run_clocks_on("2026-04-01")
        expect(billed).to eq([["2025-12-01", 3100], ["2026-01-01", 3100], ["2026-04-01", 3100]])
      end

      it "credits nothing for a skipped period when it is terminated after the reactivation" do
        subscribe(at: Time.utc(2025, 12, 1))
        run_clocks_on("2026-01-01")
        pause_billing
        travel_to(Time.utc(2026, 3, 20, 10)) { terminate_subscription(subscription) }

        expect(billed).to eq([["2025-12-01", 3100], ["2026-01-01", 3100], ["2026-03-20", 0]])
        expect(customer.credit_notes).to be_empty
      end

      it "bills only the new plan when it is upgraded after the reactivation" do
        subscribe(at: Time.utc(2025, 12, 1))
        run_clocks_on("2026-01-01")
        pause_billing
        subscribe(at: Time.utc(2026, 3, 20, 10), to: create_monthly_plan(6200))

        # 200 cents a day, from March 20 to 31.
        expect(billed.last).to eq(["2026-03-20", 2400])
        expect(customer.credit_notes).to be_empty
      end

      it "credits the prepaid days after an end date that passed" do
        subscribe(at: Time.utc(2025, 12, 1), ending_at: "2026-01-21T00:00:00Z")
        run_clocks_on("2026-01-01")
        pause_billing

        # 100 cents a day, from January 22 to 31.
        expect(customer.credit_notes.sole.credit_amount_cents).to eq(1000)
        expect(subscription.reload).to have_attributes(status: "terminated", terminated_at: Time.utc(2026, 1, 21))
      end

      it "credits nothing when it ended in a skipped period" do
        subscribe(at: Time.utc(2025, 12, 1), ending_at: "2026-02-15T00:00:00Z")
        run_clocks_on("2026-01-01")
        pause_billing
        expect(customer.credit_notes).to be_empty
        expect(subscription.reload).to be_terminated
      end

      it "bills one due to start during the pause from the reactivation" do
        subscribe(at: Time.utc(2026, 1, 5), subscription_at: "2026-02-01T00:00:00Z")
        deactivate
        run_clocks_on("2026-02-01", "2026-03-01")
        reactivate
        run_clocks_on("2026-04-01")

        # 100 cents a day, from March 10 to 31.
        expect(billed).to eq([["2026-03-10", 2200], ["2026-04-01", 3100]])
      end

      context "with a trial that ended during the pause" do
        let(:trial_period) { 30 }

        it "bills from the reactivation" do
          subscribe(at: Time.utc(2026, 1, 5))
          deactivate
          run_clocks_on("2026-02-01", "2026-02-04", "2026-03-01")
          reactivate
          run_clocks_on("2026-04-01")

          # 100 cents a day, from March 10 to 31.
          expect(billed).to eq([["2026-03-10", 2200], ["2026-04-01", 3100]])
        end
      end
    end

    context "with a downgrade due during the pause" do
      let(:new_plan) { create_monthly_plan(310) }

      def downgrade(**params)
        subscribe(at: Time.utc(2025, 12, 1))
        run_clocks_on("2026-01-01")
        subscribe(at: Time.utc(2026, 1, 10), to: new_plan, **params)
      end

      it "bills the next period at the new price" do
        downgrade
        pause_billing
        run_clocks_on("2026-04-01", "2026-05-01")

        expect(billed).to eq([["2026-01-01", 3100], ["2026-04-01", 310], ["2026-05-01", 310]])
        expect(customer.subscriptions.active.sole).to have_attributes(plan: new_plan, started_at: Time.utc(2026, 2, 1))
      end

      it "ends both subscriptions when the new one ended during the pause too" do
        downgrade(ending_at: "2026-02-20T00:00:00Z")
        pause_billing
        run_clocks_on("2026-04-01", "2026-05-01")

        expect(billed).to eq([["2026-01-01", 3100]])
        expect(customer.subscriptions.order(:created_at).map { [it.status, it.terminated_at] })
          .to eq([["terminated", Time.utc(2026, 2, 1)], ["terminated", Time.utc(2026, 2, 20)]])
      end

      context "when paid in advance" do
        let(:pay_in_advance) { true }

        it "bills the next period at the new price" do
          downgrade
          pause_billing
          run_clocks_on("2026-04-01")
          expect(billed).to eq([["2025-12-01", 3100], ["2026-01-01", 3100], ["2026-04-01", 310]])
          expect(customer.credit_notes).to be_empty
        end
      end
    end

    context "with usage" do
      let(:plan) { create_monthly_plan(0) }
      let(:metric) { create(:billable_metric, organization:, aggregation_type: "sum_agg", field_name: "total", recurring:) }
      let(:recurring) { false }

      before { create(:standard_charge, plan:, billable_metric: metric, properties: {amount: "1"}) }

      def bill_usage_around_pause
        subscribe(at: Time.utc(2025, 12, 1))
        travel_to(Time.utc(2025, 12, 5)) { ingest_event(subscription, metric, 10) }
        run_clocks_on("2026-01-01")
        travel_to(Time.utc(2026, 1, 10)) { ingest_event(subscription, metric, 5) }
        pause_billing
        travel_to(Time.utc(2026, 3, 15)) { ingest_event(subscription, metric, 3) }
        run_clocks_on("2026-04-01")
      end

      it "leaves out the usage of the skipped periods" do
        bill_usage_around_pause
        # 10 units in December, then 3 in March.
        expect(billed).to eq([["2026-01-01", 1000], ["2026-04-01", 300]])
      end

      context "with a recurring metric" do
        let(:recurring) { true }

        it "keeps the units added before the pause" do
          bill_usage_around_pause
          # 10 units in December, then 10 + 5 + 3 in March.
          expect(billed).to eq([["2026-01-01", 1000], ["2026-04-01", 1800]])
        end
      end

      context "with a minimum commitment", :premium do
        before { create(:commitment, :minimum_commitment, plan:, amount_cents: 5000) }

        it "charges the commitment of the billed periods only" do
          bill_usage_around_pause
          expect(billed).to eq([["2026-01-01", 5000], ["2026-04-01", 5000]])
        end
      end
    end

    context "with fixed charges" do
      let(:plan) { create_monthly_plan(0) }

      before do
        create(:fixed_charge, plan:, add_on: create(:add_on, organization:), units: 2, pay_in_advance: false, properties: {amount: "10"})
        create(:fixed_charge, plan:, add_on: create(:add_on, organization:), units: 1, pay_in_advance: true, properties: {amount: "7"})
      end

      it "bills them once for the next billing date" do
        subscribe(at: Time.utc(2025, 12, 1))
        run_clocks_on("2026-01-01")
        pause_billing
        run_clocks_on("2026-04-01")
        # 7.00 in advance, plus 2 units at 10.00 in arrears.
        expect(billed).to eq([["2025-12-01", 700], ["2026-01-01", 2700], ["2026-04-01", 2700]])
      end
    end
  end

  context "with a contract" do
    let(:contract) { create(:contract, organization:, customer:, status:, started_at:) }
    let(:status) { :active }
    let(:started_at) { Time.utc(2025, 12, 1) }
    let(:product) { create(:product, :fixed, organization:) }
    let(:units) { 1 }
    let(:billing_timing) { "arrears" }
    let(:rate_card) { create(:rate_card, organization:, product:, billing_timing:, currency: "USD", proration: product.fixed?) }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, units:,
        next_billing_at: (billing_timing == "advance") ? started_at : started_at + 1.month,
        effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
    end

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2025, 12, 1), rate_properties: {"amount" => "31"})
      contract_rate_card
    end

    def run_clocks
      clock_job do
        Clock::ActivateContractsJob.perform_later
        Clock::ScheduleBillingOperationsJob.perform_later
      end
    end

    def change_units(new_units, at:, apply_units:)
      travel_to(at) do
        api_call do
          put_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards/#{rate_card.code}",
            {applied_rate_card: {units: new_units, apply_units:}})
        end
      end
    end

    it "bills nothing for the pause, then the full next period" do
      run_clocks_on("2026-01-01")
      pause_billing
      run_clocks_on("2026-04-01")

      expect(billed).to eq([["2026-01-01", 3100], ["2026-04-01", 3100]])
      expect(contract_rate_card.billing_operations.where.not(invoice_id: nil).order(:billing_at).last).to have_attributes(
        coverage_started_at: Time.utc(2026, 3, 1), coverage_ended_at: Time.utc(2026, 4, 1)
      )
    end

    it "bills only the days used in the current period when it is terminated after the reactivation" do
      run_clocks_on("2026-01-01")
      pause_billing
      travel_to(Time.utc(2026, 3, 20)) do
        Contracts::TerminateService.call!(contract: contract.reload, timestamp: Time.current)
        perform_all_enqueued_jobs
      end

      # 100 cents a day, from March 1 to 19.
      expect(billed).to eq([["2026-01-01", 3100], ["2026-03-20", 1900]])
    end

    it "bills the dates between two pauses" do
      run_clocks_on("2026-01-01")
      deactivate
      reactivate(at: Time.utc(2026, 2, 10))
      run_clocks_on("2026-03-01")
      deactivate(at: Time.utc(2026, 3, 15))
      reactivate(at: Time.utc(2026, 4, 10))
      run_clocks_on("2026-05-01")

      expect(billed).to eq([["2026-01-01", 3100], ["2026-03-01", 3100], ["2026-05-01", 3100]])
    end

    it "applies the units change due during the pause" do
      run_clocks_on("2026-01-01")
      change_units(3, at: Time.utc(2026, 1, 10), apply_units: "next_billing_cycle")
      pause_billing
      run_clocks_on("2026-04-01")
      expect(billed).to eq([["2026-01-01", 3100], ["2026-04-01", 9300]])
    end

    it "applies the price change due during the pause" do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.utc(2026, 2, 15), rate_properties: {"amount" => "62"})
      run_clocks_on("2026-01-01")
      pause_billing
      run_clocks_on("2026-04-01")
      expect(billed).to eq([["2026-01-01", 3100], ["2026-04-01", 6200]])
    end

    context "when paid in advance" do
      let(:billing_timing) { "advance" }

      it "bills the next period in full" do
        run_clocks_on("2025-12-01", "2026-01-01")
        pause_billing
        run_clocks_on("2026-04-01")
        expect(billed).to eq([["2025-12-01", 3100], ["2026-01-01", 3100], ["2026-04-01", 3100]])
      end

      it "bills only the added units of the current period when they change after the reactivation" do
        run_clocks_on("2025-12-01", "2026-01-01")
        pause_billing
        change_units(3, at: Time.utc(2026, 3, 20), apply_units: "now")
        run_clocks_on("2026-03-21", "2026-04-01")

        # 2 units at 100 cents a day, from March 20 to 31, then 3 units in full.
        expect(billed.last(2).map(&:last)).to eq([2400, 9300])
      end

      context "when it was due to start during the pause" do
        let(:status) { :pending }
        let(:started_at) { Time.utc(2026, 2, 1) }

        it "bills from the reactivation" do
          deactivate
          run_clocks_on("2026-02-01", "2026-03-01")
          reactivate
          run_clocks_on("2026-03-11", "2026-04-01")

          # 100 cents a day, from March 10 to 31.
          expect(billed.map(&:last)).to eq([2200, 3100])
        end
      end
    end

    context "with usage" do
      let(:product) { create(:product, organization:, billable_metric: metric) }
      let(:units) { nil }
      let(:metric) { create(:billable_metric, organization:, aggregation_type: "sum_agg", field_name: "total", recurring:) }
      let(:recurring) { false }

      def ingest(value, at:)
        create(:event, organization:, customer:, code: metric.code, external_subscription_id: contract.external_id,
          timestamp: at, created_at: at, properties: {"total" => value})
      end

      def bill_usage_around_pause
        ingest(10, at: Time.utc(2025, 12, 5))
        run_clocks_on("2026-01-01")
        ingest(5, at: Time.utc(2026, 1, 10))
        pause_billing
        ingest(3, at: Time.utc(2026, 3, 15))
        run_clocks_on("2026-04-01")
      end

      it "leaves out the usage of the skipped periods" do
        bill_usage_around_pause
        # 10 units in December, then 3 in March, at 31.00.
        expect(billed).to eq([["2026-01-01", 31_000], ["2026-04-01", 9300]])
      end

      context "with a recurring metric" do
        let(:recurring) { true }

        it "keeps the units added before the pause" do
          bill_usage_around_pause
          # 10 units in December, then 10 + 5 + 3 in March, at 31.00.
          expect(billed).to eq([["2026-01-01", 31_000], ["2026-04-01", 55_800]])
        end
      end
    end
  end
end
