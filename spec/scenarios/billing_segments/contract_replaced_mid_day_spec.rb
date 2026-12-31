# frozen_string_literal: true

require "rails_helper"

# Both contracts share an external id, so both match every event: the instant of the
# replacement alone decides which one bills it.
describe "A contract replaced during the day bills each usage event once", :premium do
  let(:organization) { create(:organization, feature_flags: %w[product_catalog contract_alerts], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "replaced-customer") }
  let(:zone) { Time.find_zone("America/New_York") }
  let(:started_at) { zone.parse("2026-12-01 00:00:00") }
  let(:replaced_at) { zone.parse("2026-12-28 14:00:00") }
  let(:billing_timing) { "arrears" }
  let(:rate) { {rate_model: "standard", rate_properties: {amount: "1"}} }
  let(:next_rates) { [] }
  let(:invoice_grace_period) { 0 }

  def create_contract(code:, at:, **params)
    travel_to(at, with_usec: true) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          external_id: "replaced-contract", code:, external_customer_id: "replaced-customer", plan_code: "usage-plan", **params
        }})
      end
    end
    organization.contracts.find_by!(code:)
  end

  def terminate_contract(at:)
    travel_to(at, with_usec: true) do
      api_call { delete_with_token(organization, "/api/v2/contracts/replaced-contract") }
    end
  end

  def send_usage(at:, quantity:)
    travel_to(at) do
      create_event({
        external_contract_id: "replaced-contract", code: "api-calls",
        timestamp: at.to_f, properties: {"quantity" => quantity}
      })
    end
  end

  # A contract's cycles are anchored on its start day.
  def bill_first_cycle(contract)
    travel_to(contract.started_at.in_time_zone(zone).beginning_of_day + 1.month + 10.minutes) do
      clock_job { Clock::ScheduleBillingOperationsJob.perform_later }
    end
  end

  def usage_at(contract, timestamp)
    travel_to(timestamp) do
      api_call do
        get_with_token(organization, "/api/v2/contracts/replaced-contract/current_usage", {contract_code: contract.code, apply_taxes: false})
      end
      json.dig(:current_usage, :amount_cents)
    end
  end

  around do |example|
    travel_to(started_at - 1.day)
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "replaced-customer", timezone: zone.tzinfo.name, currency: "USD", billing_configuration: {invoice_grace_period:}})
    create_metric({name: "API calls", code: "api-calls", aggregation_type: "sum_agg", field_name: "quantity"})

    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: "API calls", code: "api-calls", product_type: "metered", billable_metric_code: "api-calls"
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: "API calls", code: "api-calls-card", product_code: "api-calls", currency: "USD", billing_timing:,
        rates: [{code: "rate", effective_from: started_at.iso8601, billing_interval_unit: "month", **rate}, *next_rates]
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Usage plan", code: "usage-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/usage-plan/applied_rate_cards", {
        applied_rate_card: {rate_card_code: "api-calls-card"}
      })
    end
  end

  context "with usage billed in arrears" do
    let(:first_contract) { create_contract(code: "first", at: started_at) }
    let(:second_contract) { create_contract(code: "second", at: replaced_at) }

    before do
      first_contract
      send_usage(at: zone.parse("2026-12-27 10:00:00"), quantity: 100)
      send_usage(at: zone.parse("2026-12-28 10:00:00"), quantity: 10)
      terminate_contract(at: replaced_at)
    end

    it "bills the usage before the replacement on the first contract and the rest on the second" do
      expect(usage_at(second_contract, replaced_at + 1.hour)).to eq(0)

      send_usage(at: replaced_at, quantity: 2)
      send_usage(at: zone.parse("2026-12-28 16:00:00"), quantity: 3)

      expect(usage_at(second_contract, replaced_at + 3.hours)).to eq(500)

      bill_first_cycle(second_contract)

      expect(first_contract.fees.sum(:amount_cents)).to eq(11_000) # (100 + 10) units * $1
      expect(second_contract.fees.sum(:amount_cents)).to eq(500) # (2 + 3) units * $1
    end

    it "records only the usage of the second contract in its daily usage" do
      second_contract
      send_usage(at: zone.parse("2026-12-28 16:00:00"), quantity: 5)

      travel_to(zone.parse("2026-12-29 00:30:00")) do
        DailyUsages::ComputeContractJob.perform_now(second_contract, timestamp: Time.current)
      end

      expect(second_contract.daily_usages.map { it.usage["amount_cents"] }).to eq([500]) # 5 units * $1
    end

    context "when the second contract starts before the end of the first" do
      let(:second_contract) { create_contract(code: "second", at: replaced_at + 1.minute, started_at: backdated_to) }
      let(:backdated_to) { "2026-12-28T00:00:00Z" }

      it "bills the usage the first contract already billed once" do
        send_usage(at: zone.parse("2026-12-28 16:00:00"), quantity: 5)

        expect(usage_at(second_contract, replaced_at + 3.hours)).to eq(500)
        expect(second_contract.started_at).to be_within(1.second).of(first_contract.reload.terminated_at)

        bill_first_cycle(second_contract)

        expect(first_contract.fees.sum(:amount_cents)).to eq(11_000)
        expect(second_contract.fees.sum(:amount_cents)).to eq(500)
      end

      context "when the final draft invoice of the first contract was deleted" do
        let(:backdated_to) { started_at.iso8601 }

        let(:invoice_grace_period) { 3 }

        it "takes over the usage of the first contract" do
          travel_to(replaced_at + 30.seconds) do
            api_call { delete_with_token(organization, "/api/v2/invoices/#{first_contract.invoices.draft.sole.id}") }
          end

          expect(usage_at(second_contract, replaced_at + 3.hours)).to eq(11_000)
        end
      end
    end

    context "when the price changes between the local midnight and the replacement" do
      let(:zone) { Time.find_zone("Asia/Tokyo") }
      let(:next_rates) do
        [{code: "new", effective_from: "2026-12-28T00:00:00Z", billing_interval_unit: "month", rate_model: "standard", rate_properties: {amount: "2"}}]
      end

      it "prices the usage of each contract with the rate of its instant" do
        second_contract
        send_usage(at: zone.parse("2026-12-28 16:00:00"), quantity: 5)

        expect(usage_at(second_contract, replaced_at + 3.hours)).to eq(1_000)

        bill_first_cycle(second_contract)

        expect(first_contract.fees.sum(:amount_cents)).to eq(12_000) # 100 units * $1 + 10 units * $2
        expect(second_contract.fees.sum(:amount_cents)).to eq(1_000) # 5 units * $2
      end
    end

    context "when the replacement happens at local midnight" do
      let(:replaced_at) { zone.parse("2026-12-29 00:00:00") }

      it "splits the usage at midnight" do
        second_contract
        send_usage(at: replaced_at, quantity: 5)
        bill_first_cycle(second_contract)

        expect(first_contract.fees.sum(:amount_cents)).to eq(11_000)
        expect(second_contract.fees.sum(:amount_cents)).to eq(500)
      end
    end
  end

  context "when the final draft invoice was deleted after a finalized one" do
    let(:invoice_grace_period) { 3 }
    let(:replaced_at) { zone.parse("2027-01-10 14:00:00") }
    let(:first_contract) { create_contract(code: "first", at: started_at) }

    before do
      first_contract
      send_usage(at: zone.parse("2026-12-27 10:00:00"), quantity: 100)
      bill_first_cycle(first_contract)
      travel_to(zone.parse("2027-01-05 12:00:00")) { perform_finalize_refresh }
      send_usage(at: zone.parse("2027-01-08 10:00:00"), quantity: 10)
      terminate_contract(at: replaced_at)
      travel_to(replaced_at + 30.seconds) do
        api_call { delete_with_token(organization, "/api/v2/invoices/#{first_contract.invoices.draft.sole.id}") }
      end
    end

    it "takes over only the usage of the deleted invoice" do
      second_contract = create_contract(code: "second", at: replaced_at + 1.minute, started_at: started_at.iso8601)

      expect(second_contract.started_at).to eq(zone.parse("2027-01-01 00:00:00"))

      travel_to(zone.parse("2027-02-01 00:10:00")) do
        clock_job { Clock::ScheduleBillingOperationsJob.perform_later }
      end

      expect(first_contract.invoices.finalized.sum(:fees_amount_cents)).to eq(10_000) # 100 units * $1
      expect(second_contract.fees.sum(:amount_cents)).to eq(1_000) # 10 units * $1
    end
  end

  context "when the second contract starts within the millisecond the first one ended" do
    let(:replaced_at) { zone.parse("2026-12-28 14:00:00.500456") }

    it "bills an event of that millisecond on the first contract only" do
      first_contract = create_contract(code: "first", at: started_at)
      send_usage(at: zone.parse("2026-12-28 14:00:00.5"), quantity: 10)
      terminate_contract(at: replaced_at)
      second_contract = create_contract(code: "second", at: replaced_at)

      expect(usage_at(second_contract, replaced_at + 1.hour)).to eq(0)

      bill_first_cycle(second_contract)

      expect(first_contract.fees.sum(:amount_cents)).to eq(1_000) # 10 units * $1
      expect(second_contract.fees.sum(:amount_cents)).to eq(0)
    end
  end

  context "with usage billed in advance" do
    let(:billing_timing) { "advance" }

    it "bills no event dated before a contract that starts during the day" do
      contract = create_contract(code: "first", at: replaced_at)
      send_usage(at: replaced_at - 4.hours, quantity: 10)
      send_usage(at: replaced_at, quantity: 3)
      send_usage(at: replaced_at + 2.hours, quantity: 5)

      expect(contract.fees.order(:created_at).pluck(:amount_cents)).to eq([300, 500])
    end
  end

  context "with graduated usage billed in advance" do
    let(:billing_timing) { "advance" }
    let(:rate) do
      {rate_model: "graduated", rate_properties: {graduated_ranges: [
        {to_value: "10", per_unit_amount: "1", flat_amount: "0"},
        {to_value: nil, per_unit_amount: "2", flat_amount: "0"}
      ]}}
    end

    it "starts the tiers of the second contract from its own usage" do
      first_contract = create_contract(code: "first", at: started_at)
      send_usage(at: zone.parse("2026-12-28 10:00:00"), quantity: 10)
      terminate_contract(at: replaced_at)
      second_contract = create_contract(code: "second", at: replaced_at)
      send_usage(at: zone.parse("2026-12-28 16:00:00"), quantity: 5)

      expect(first_contract.fees.sum(:amount_cents)).to eq(1_000) # 10 units * $1
      expect(second_contract.fees.sum(:amount_cents)).to eq(500) # 5 units * $1, still in the first tier
    end
  end

  context "with a usage alert the first contract already triggered" do
    let(:started_at) { zone.parse("2026-12-28 09:00:00") }
    let(:alert) { organization.contract_alerts.find_by!(code: "units") }

    def evaluate_alerts(contract, at:)
      travel_to(at) do
        activity = UsageMonitoring::ContractActivity.find_by(contract:) || create(:contract_activity, organization:, contract:)
        UsageMonitoring::ProcessContractActivityJob.perform_now(activity.id)
        perform_all_enqueued_jobs
      end
    end

    it "triggers it again when the second contract crosses the threshold on its own usage" do
      first_contract = create_contract(code: "first", at: started_at)
      travel_to(started_at) do
        api_call do
          post_with_token(organization, "/api/v2/contracts/replaced-contract/alerts", {alert: {
            code: "units", alert_type: "usage_units",
            scope: [{type: "contract", product_code: "api-calls"}], thresholds: [{code: "high", value: "8"}]
          }})
        end
      end
      send_usage(at: zone.parse("2026-12-28 10:00:00"), quantity: 10)
      evaluate_alerts(first_contract, at: zone.parse("2026-12-28 11:00:00"))
      terminate_contract(at: replaced_at)
      second_contract = create_contract(code: "second", at: replaced_at)
      send_usage(at: zone.parse("2026-12-28 16:00:00"), quantity: 9)
      evaluate_alerts(second_contract, at: zone.parse("2026-12-28 17:00:00"))

      expect(alert.triggered_alerts.order(:triggered_at).pluck(:current_value)).to eq([10, 9])
    end
  end

  context "when the contract replaces a subscription" do
    let(:subscription) { customer.subscriptions.find_by!(external_id: "replaced-contract") }

    before do
      metric = organization.billable_metrics.find_by!(code: "api-calls")
      plan = create(:plan, organization:, code: "v1-plan", amount_cents: 0, amount_currency: "USD", interval: :monthly)
      create(:standard_charge, plan:, billable_metric: metric, properties: {amount: "1"})

      travel_to(started_at) do
        create_subscription({
          external_customer_id: "replaced-customer", external_id: "replaced-contract", plan_code: "v1-plan"
        })
      end
      send_usage(at: zone.parse("2026-12-28 10:00:00"), quantity: 10)
    end

    context "when it ends during its first month" do
      let(:usage_at_replacement) { 0 }

      before do
        send_usage(at: replaced_at, quantity: usage_at_replacement)
        travel_to(replaced_at) { terminate_subscription(subscription) }
      end

      it "bills the usage before the replacement on the subscription only" do
        contract = create_contract(code: "second", at: replaced_at)
        send_usage(at: zone.parse("2026-12-28 16:00:00"), quantity: 5)
        bill_first_cycle(contract)

        expect(subscription.fees.charge.sum(:amount_cents)).to eq(1_000)
        expect(contract.fees.sum(:amount_cents)).to eq(500)
      end

      it "bills it once when the contract starts before the end of the subscription" do
        contract = create_contract(code: "second", at: replaced_at + 1.minute, started_at: "2026-12-28T00:00:00Z")
        send_usage(at: zone.parse("2026-12-28 16:00:00"), quantity: 5)
        bill_first_cycle(contract)

        expect(subscription.fees.charge.sum(:amount_cents)).to eq(1_000)
        expect(contract.fees.sum(:amount_cents)).to eq(500)
      end

      context "with an event at the instant of the replacement" do
        let(:usage_at_replacement) { 7 }

        it "bills it on the subscription only" do
          contract = create_contract(code: "second", at: replaced_at)
          bill_first_cycle(contract)

          expect(subscription.fees.charge.sum(:amount_cents)).to eq(1_700) # (10 + 7) units * $1
          expect(contract.fees.sum(:amount_cents)).to eq(0)
        end
      end
    end

    context "when a progressive invoice billed part of the month and the final invoice was skipped", transaction: false do
      before do
        organization.update!(premium_integrations: ["progressive_billing"])
        create(:usage_threshold, plan: subscription.plan, amount_cents: 1_000)
      end

      it "bills only the usage sent after the progressive invoice on the contract" do
        invoiced_at = zone.parse("2026-12-28 11:00:00")
        travel_to(invoiced_at) { perform_usage_update }
        send_usage(at: zone.parse("2026-12-28 12:00:00"), quantity: 4)
        travel_to(replaced_at) { terminate_subscription(subscription, params: {on_termination_invoice: "skip"}) }
        contract = create_contract(code: "second", at: replaced_at + 1.minute, started_at: started_at.iso8601)
        bill_first_cycle(contract)

        expect(contract.started_at).to eq(invoiced_at + 0.001r)
        expect(subscription.fees.charge.sum(:amount_cents)).to eq(1_000) # 10 units * $1
        expect(contract.fees.sum(:amount_cents)).to eq(400) # 4 units * $1
      end
    end

    context "when an earlier month was invoiced and the last one was not" do
      let(:replaced_at) { zone.parse("2027-01-10 14:00:00") }

      def invoice_december
        travel_to(zone.parse("2027-01-01 12:00:00")) { perform_billing }
        travel_to(zone.parse("2027-01-05 12:00:00")) { perform_finalize_refresh }
        send_usage(at: zone.parse("2027-01-08 10:00:00"), quantity: 4)
      end

      def expect_january_on_the_contract
        contract = create_contract(code: "second", at: replaced_at + 1.minute, started_at: started_at.iso8601)

        expect(contract.started_at).to eq(zone.parse("2027-01-01 00:00:00"))

        travel_to(zone.parse("2027-02-01 00:10:00")) do
          clock_job { Clock::ScheduleBillingOperationsJob.perform_later }
        end

        expect(subscription.fees.charge.joins(:invoice).merge(Invoice.finalized).sum(:amount_cents)).to eq(1_000) # 10 units * $1
        expect(contract.fees.sum(:amount_cents)).to eq(400) # 4 units * $1
      end

      it "bills only the last month on the contract after a termination without an invoice" do
        invoice_december
        travel_to(replaced_at) { terminate_subscription(subscription, params: {on_termination_invoice: "skip"}) }

        expect_january_on_the_contract
      end

      context "with a grace period" do
        let(:invoice_grace_period) { 3 }

        it "bills only the last month on the contract after its draft invoice was deleted" do
          invoice_december
          travel_to(replaced_at) { terminate_subscription(subscription) }
          travel_to(replaced_at + 30.seconds) do
            api_call { delete_with_token(organization, "/api/v1/invoices/#{subscription.invoices.draft.sole.id}") }
          end

          expect_january_on_the_contract
        end
      end
    end
  end
end
