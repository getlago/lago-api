# frozen_string_literal: true

require "rails_helper"

# Each contract rate card records its daily usage on the day of the timezone it stored, which a
# later change of the customer's timezone does not move.
RSpec.describe "Contract daily usage on each card's timezone", :premium do
  let(:organization) do
    create(:organization, feature_flags: ["product_catalog"], premium_integrations: ["revenue_analytics"], webhook_url: nil)
  end
  let(:customer) { organization.customers.find_by!(external_id: "du-tz-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "du-tz-contract") }
  let(:contract_start_at) { Time.utc(2027, 1, 1) }
  let(:local_timezone) { "Asia/Tokyo" }
  let(:local_card) { contract.applied_rate_cards.joins(:rate_card).find_by!(rate_cards: {code: "du-local-card"}) }
  let(:utc_card) { contract.applied_rate_cards.joins(:rate_card).find_by!(rate_cards: {code: "du-utc-card"}) }

  around do |example|
    travel_to(Time.utc(2026, 12, 20))
    example.run
  ensure
    travel_back
  end

  def create_metered_card(code:, amount:)
    create_metric({name: code, code:, aggregation_type: "sum_agg", field_name: "quantity"})
    api_call do
      post_with_token(organization, "/api/v2/products", {product: {
        name: code, code: "#{code}-product", product_type: "metered", billable_metric_code: code
      }})
    end
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: code, code: "#{code}-card", product_code: "#{code}-product", currency: "USD",
        billing_timing: "arrears", proration: false,
        rates: [{
          code: "#{code}-rate", effective_from: Time.utc(2027, 1, 1).iso8601, rate_model: "standard",
          billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {amount:}
        }]
      }})
    end
  end

  def send_event(code, at, quantity)
    travel_to(at) do
      create_event({external_contract_id: "du-tz-contract", code:, timestamp: at.to_i, properties: {quantity:}})
    end
  end

  def run_daily_usage(at)
    travel_to(at) do
      Clock::ComputeAllDailyUsagesJob.perform_now
      perform_all_enqueued_jobs
    end
  end

  before do
    create_or_update_customer({external_id: "du-tz-customer", timezone: local_timezone, currency: "USD"})
    create_metered_card(code: "du-local", amount: "1")
    create_metered_card(code: "du-utc", amount: "2")
    api_call { post_with_token(organization, "/api/v2/plans", {plan: {name: "Plan", code: "du-tz-plan", currency: "USD"}}) }
    api_call do
      post_with_token(organization, "/api/v2/plans/du-tz-plan/applied_rate_cards", {applied_rate_card: {rate_card_code: "du-local-card"}})
    end
    # The plan's card is materialized while the customer is in Tokyo, and stores that timezone.
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        code: "du-tz-contract", external_id: "du-tz-contract", external_customer_id: "du-tz-customer",
        plan_code: "du-tz-plan", started_at: contract_start_at.iso8601
      }})
    end

    # The customer then moves to UTC: the card added after that stores UTC.
    travel_to(Time.utc(2026, 12, 21)) do
      create_or_update_customer({external_id: "du-tz-customer", timezone: "UTC"})
      api_call do
        post_with_token(organization, "/api/v2/contracts/du-tz-contract/applied_rate_cards", {
          applied_rate_card: {rate_card_code: "du-utc-card"}
        })
      end
    end

    travel_to(contract_start_at + 5.minutes) { perform_enqueued_jobs { Clock::ActivateContractsJob.perform_now } }
  end

  it "records each card's day on its own timezone, once" do
    expect(contract.reload.status).to eq("active")
    expect(customer.reload.applicable_timezone).to eq("UTC")
    expect([local_card.billing_timezone, utc_card.billing_timezone]).to eq(["Asia/Tokyo", "UTC"])

    send_event("du-local", Time.utc(2027, 2, 5, 10), 10)
    send_event("du-utc", Time.utc(2027, 2, 9, 12), 3)
    send_event("du-local", Time.utc(2027, 2, 10, 10), 5) # Feb 10, 19:00 in Tokyo
    send_event("du-utc", Time.utc(2027, 2, 10, 12), 4)

    # Feb 11, 00:05 in Tokyo: the Tokyo card enters a new day, the UTC customer does not.
    run_daily_usage(Time.utc(2027, 2, 10, 15, 5))

    send_event("du-local", Time.utc(2027, 2, 10, 16), 7) # Feb 11, 01:00 in Tokyo: after the recorded day

    # Feb 11, 00:05 in UTC: the UTC card enters a new day, the Tokyo card's Feb 10 is recorded.
    run_daily_usage(Time.utc(2027, 2, 11, 0, 5))
    # Next run of the scheduling window: nothing left to record.
    run_daily_usage(Time.utc(2027, 2, 11, 1, 5))

    rows = DailyUsage.where(contract:).order(:usage_date, :created_at).map do |daily_usage|
      [
        daily_usage.contract_rate_card_id,
        daily_usage.usage_date,
        daily_usage.usage["amount_cents"],
        daily_usage.usage["issuing_date"]
      ]
    end
    expect(rows).to eq([
      # The UTC card's Feb 9, read at its end: the Feb 10 event is not in it.
      [utc_card.id, Date.new(2027, 2, 9), 600, "2027-03-01"], # 3 units at 2 USD
      # Feb 10 ends at 15:00 UTC, before the 16:00 event. The issuing date is March 1 in Tokyo, Feb 28 in UTC.
      [local_card.id, Date.new(2027, 2, 10), 1_500, "2027-03-01"], # (10 + 5) units at 1 USD
      [utc_card.id, Date.new(2027, 2, 10), 1_400, "2027-03-01"] # (3 + 4) units at 2 USD
    ])
  end

  context "when the local card crosses the spring DST change" do
    let(:local_timezone) { "America/New_York" }
    let(:contract_start_at) { Time.utc(2027, 1, 1, 5) } # January 1 midnight in New York.

    it "prices events on its March coverage and records the last event of the 23-hour day" do
      send_event("du-local", Time.utc(2027, 3, 14, 5), 10)
      send_event("du-local", Time.utc(2027, 3, 15, 3, 59, 59), 5)
      send_event("du-local", Time.utc(2027, 3, 15, 4), 7) # Midnight on March 15 in New York.
      at = Time.utc(2027, 3, 15, 4, 5)

      usage = travel_to(at) do
        api_call do
          get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/current_usage", {rate_card_code: "du-local-card"})
        end
      end
      card_usage = usage[:current_usage][:rate_cards].sole
      expect(Time.iso8601(card_usage[:from_datetime])).to eq(Time.utc(2027, 3, 1, 5))
      expect(Time.iso8601(card_usage[:to_datetime])).to eq(BillingSegment.inclusive_end(Time.utc(2027, 4, 1, 4)))
      expect(card_usage[:amount_cents]).to eq((10 + 5 + 7) * 100)

      run_daily_usage(at)

      row = local_card.daily_usages.sole
      expect(row.usage_date).to eq(Date.new(2027, 3, 14))
      expect(row.usage["amount_cents"]).to eq((10 + 5) * 100) # The seven units belong to March 15.
    end
  end
end
