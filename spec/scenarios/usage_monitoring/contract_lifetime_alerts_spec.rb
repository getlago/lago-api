# frozen_string_literal: true

require "rails_helper"

# A lifetime alert adds up the billed periods of every contract of its external id and the open period. A period that
# closes leaves the open usage before the hourly billing run writes its fees, so lifetime alerts wait for that run.
# A voided invoice leaves the value without waiting for an event.
describe "Lifetime contract alerts across periods, a replaced contract and a void", :premium do
  let(:organization) do
    create(:organization, feature_flags: %w[product_catalog contract_alerts contract_lifetime_alerts],
      webhook_url: "https://example.com/webhooks")
  end
  let(:customer) { organization.customers.find_by!(external_id: "lifetime-customer") }
  let(:amount_alert) { organization.contract_alerts.find_by!(code: "lifetime-spend") }
  let(:tokens_alert) { organization.contract_alerts.find_by!(code: "lifetime-tokens") }
  let(:monthly_alert) { organization.contract_alerts.find_by!(code: "monthly-tokens") }
  let(:january) { Time.zone.parse("2027-01-01") }
  let(:february) { Time.zone.parse("2027-02-01") }
  let(:march) { Time.zone.parse("2027-03-01") }
  let(:april) { Time.zone.parse("2027-04-01") }

  include_context "with webhook tracking"

  around do |example|
    travel_to(Time.zone.parse("2026-12-31 12:00:00"))
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "lifetime-customer", timezone: "UTC", currency: "USD"})
    create_metric({name: "Tokens", code: "tokens", aggregation_type: "sum_agg", field_name: "quantity"})
    create_metric({name: "Calls", code: "calls", aggregation_type: "sum_agg", field_name: "quantity"})

    %w[tokens calls].each do |code|
      api_call do
        post_with_token(organization, "/api/v2/products", {product: {
          name: code.capitalize, code:, product_type: "metered", billable_metric_code: code
        }})
      end
    end

    add_rate_card(code: "tokens-card", product_code: "tokens", billing_timing: "arrears", amount: "0.01")
    # Paid per event and kept off invoices: its fees have no invoice
    add_rate_card(code: "calls-card", product_code: "calls", billing_timing: "advance", amount: "1",
      display_on_invoice: false)

    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Lifetime plan", code: "lifetime-plan", currency: "USD"}})
    end
    %w[tokens-card calls-card].each do |rate_card_code|
      api_call do
        post_with_token(organization, "/api/v2/plans/lifetime-plan/applied_rate_cards", {applied_rate_card: {rate_card_code:}})
      end
    end

    travel_to(january + 5.minutes) { create_contract(code: "default", started_at: january) }

    travel_to(january + 10.minutes) do
      create_contract_alert(code: "lifetime-spend", alert_type: "usage_amount", scope: [], thresholds: [
        {code: "warn", value: "3000", notify_on: %w[triggered resolved]},
        {code: "critical", value: "6000", notify_on: %w[triggered resolved]}
      ])
      create_contract_alert(code: "lifetime-tokens", alert_type: "usage_units",
        scope: [{type: "contract", product_code: "tokens"}],
        thresholds: [{code: "tokens", value: "2500", notify_on: %w[triggered resolved]}])
      create_contract_alert(code: "monthly-tokens", alert_type: "usage_units",
        scope: [{type: "contract", product_code: "tokens"}],
        thresholds: [{code: "monthly", value: "1500"}], window: {type: "contract_interval"})
    end
  end

  it "holds each renewal until its period is billed, and keeps one value across a rate change" do
    send_event("tokens", 2_000, at: january + 9.days)
    send_event("calls", 5, at: january + 11.days)
    sweep(january + 11.days + 5.minutes)

    expect(amount_alert.reload.previous_value).to eq(2_500) # 2000 tokens × 1¢ + 5 calls × 100¢
    expect(tokens_alert.reload.previous_value).to eq(2_000)
    expect(monthly_alert.reload.previous_value).to eq(2_000)

    # January closed and is not billed yet: lifetime alerts wait, the interval alert reads its new period
    send_event("tokens", 100, at: february + 5.minutes)
    sweep(february + 6.minutes)

    expect(amount_alert.reload.previous_value).to eq(2_500)
    expect(tokens_alert.reload.previous_value).to eq(2_000)
    expect(monthly_alert.reload.previous_value).to eq(100)
    expect(UsageMonitoring::ContractActivity.where(organization:)).to be_empty

    # Billing January tracks the contract again, so the lifetime alerts are evaluated without a new event
    billing_run(february + 17.minutes)
    expect(UsageMonitoring::ContractActivity.where(organization:)).to exist
    sweep(february + 18.minutes)

    expect(amount_alert.reload.previous_value).to eq(2_600) # January's fees 2000 + 500, February's 100 tokens × 1¢
    expect(tokens_alert.reload.previous_value).to eq(2_100) # 2000 billed + 100 open
    expect(UsageMonitoring::ContractActivity.where(organization:)).to be_empty
    expect(lifetime_webhooks).to be_empty

    change_tokens_rate(at: february + 9.days, effective_from: february + 14.days, amount: "0.02")
    send_event("tokens", 1_000, at: february + 19.days)
    sweep(february + 19.days + 5.minutes)

    # 2000 + 500 billed, February's 100 tokens × 1¢ before the rate change and 1000 × 2¢ after it
    expect(amount_alert.reload.previous_value).to eq(2_000 + 500 + 100 + 2_000)
    expect(tokens_alert.reload.previous_value).to eq(3_100) # 2000 billed + 1100 open
    expect(lifetime_webhooks).to contain_exactly(
      ["alert.triggered", "lifetime-spend", "2600.0", "4600.0"],
      ["alert.triggered", "lifetime-tokens", "2100.0", "3100.0"]
    )

    send_event("calls", 1, at: march + 5.minutes)
    sweep(march + 6.minutes)

    expect(amount_alert.reload.previous_value).to eq(4_600)
    expect(tokens_alert.reload.previous_value).to eq(3_100)

    billing_run(march + 17.minutes)
    sweep(march + 18.minutes)

    expect(february_invoice.fees.sum(:amount_cents)).to eq(2_100) # 100 tokens × 1¢ + 1000 × 2¢
    expect(amount_alert.reload.previous_value).to eq(4_700) # 4600 billed, March's call × 100¢
    expect(tokens_alert.reload.previous_value).to eq(3_100)

    send_event("tokens", 500, at: march + 19.days)
    send_event("calls", 1, at: april + 5.minutes)
    sweep(april + 6.minutes)

    expect(amount_alert.reload.previous_value).to eq(4_700)
    expect(tokens_alert.reload.previous_value).to eq(3_100)

    billing_run(april + 17.minutes)
    sweep(april + 18.minutes)

    # 4700 billed, March's 500 tokens × 2¢, April's call × 100¢
    expect(amount_alert.reload.previous_value).to eq(4_700 + 1_000 + 100)
    expect(tokens_alert.reload.previous_value).to eq(3_600) # 3100 + 500
    expect(lifetime_webhooks.size).to eq(2)
  end

  it "counts the periods of a replaced contract, and resolves when one of its invoices is voided" do
    send_event("tokens", 2_000, at: january + 9.days)
    send_event("calls", 5, at: january + 11.days)
    billing_run(february + 17.minutes)
    change_tokens_rate(at: february + 9.days, effective_from: february + 14.days, amount: "0.02")
    send_event("tokens", 100, at: february + 11.days)
    send_event("tokens", 1_000, at: february + 19.days)
    billing_run(march + 17.minutes)
    sweep(march + 18.minutes)

    expect(amount_alert.reload.previous_value).to eq(4_600) # 2000 + 500 + 100 + 2000, as above
    replaced = organization.contracts.find_by!(external_id: "lifetime-contract")

    travel_to(march + 9.days) do
      api_call { delete_with_token(organization, "/api/v2/contracts/lifetime-contract") }
      create_contract(code: "renewal", started_at: march + 9.days)
    end
    renewal = organization.contracts.find_by!(external_id: "lifetime-contract", code: "renewal")

    send_event("tokens", 1_000, at: march + 14.days)
    sweep(march + 14.days + 5.minutes)

    # The replaced contract's 4600, and the renewal's 1000 tokens × 2¢
    expect(amount_alert.reload.previous_value).to eq(4_600 + 2_000)
    expect(tokens_alert.reload.previous_value).to eq(4_100) # 2000 + 1100 + 1000
    expect(lifetime_webhook_details).to include(
      {type: "alert.triggered", code: "lifetime-spend", contract_id: renewal.id, previous_value: "4600.0",
       current_value: "6600.0"}
    )

    travel_to(march + 19.days) do
      api_call { post_with_token(organization, "/api/v2/invoices/#{february_invoice.id}/void", {}) }
    end

    expect(february_invoice.reload).to be_voided
    expect(UsageMonitoring::ContractActivity.where(organization:).sole.contract_id).to eq(renewal.id)

    sweep(march + 19.days + 5.minutes)

    expect(amount_alert.reload.previous_value).to eq(6_600 - 2_100) # February's invoice left
    expect(tokens_alert.reload.previous_value).to eq(4_100 - 1_100)
    resolved = amount_alert.all_triggered_alerts.find_by!(kind: :resolved)
    expect(resolved).to have_attributes(contract_id: renewal.id, previous_value: 6_600, current_value: 4_500,
      fully_resolved: false)
    expect(resolved.crossed_thresholds.pluck("code")).to eq(["critical"])
    expect(lifetime_webhooks.last).to eq(["alert.resolved", "lifetime-spend", "6600.0", "4500.0"])
    expect(replaced.reload).to be_terminated
  end

  def add_rate_card(code:, product_code:, billing_timing:, amount:, display_on_invoice: true)
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: code, code:, product_code:, currency: "USD", billing_timing:, proration: false, display_on_invoice:,
        rates: [{
          code: "#{code}-rate", effective_from: january.iso8601, rate_model: "standard",
          billing_interval_unit: "month", rate_properties: {amount:}
        }]
      }})
    end
  end

  def create_contract(code:, started_at:)
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        external_id: "lifetime-contract", external_customer_id: "lifetime-customer", code:,
        plan_code: "lifetime-plan", started_at: started_at.iso8601
      }})
    end
  end

  def create_contract_alert(code:, alert_type:, scope:, thresholds:, window: {type: "lifetime"})
    api_call do
      post_with_token(organization, "/api/v2/contracts/lifetime-contract/alerts", {alert: {
        code:, alert_type:, scope:, thresholds:, window:
      }})
    end
  end

  def change_tokens_rate(at:, effective_from:, amount:)
    travel_to(at) do
      api_call do
        post_with_token(organization, "/api/v2/rate_cards/tokens-card/rates", {rate: {
          code: "tokens-card-rate-#{amount}", effective_from: effective_from.iso8601, billing_interval_unit: "month",
          rate_model: "standard", rate_properties: {amount:}
        }})
      end
    end
  end

  def send_event(code, quantity, at:)
    travel_to(at) do
      create_event({external_contract_id: "lifetime-contract", code:, timestamp: at.to_i, properties: {quantity:}})
    end
  end

  # The hourly billing run, at :17
  def billing_run(at)
    travel_to(at) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }
  end

  # The minute clock that evaluates the contracts with an activity
  def sweep(at)
    travel_to(at) { clock_job { Clock::ProcessAllContractActivitiesJob.perform_now } }
  end

  def february_invoice
    customer.invoices.find_by!(issuing_date: march.to_date)
  end

  def lifetime_webhooks
    lifetime_webhook_details.map { it.values_at(:type, :code, :previous_value, :current_value) }
  end

  def lifetime_webhook_details
    webhooks_sent.filter_map do |webhook|
      payload = webhook[:triggered_alert] || webhook[:resolved_alert]
      next unless payload && payload[:window] == {"type" => "lifetime"}

      {type: webhook[:webhook_type], code: payload[:alert_code], contract_id: payload[:lago_contract_id],
       previous_value: payload[:previous_value], current_value: payload[:current_value]}
    end
  end
end
