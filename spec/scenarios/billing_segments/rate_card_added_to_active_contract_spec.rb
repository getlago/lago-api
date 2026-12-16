# frozen_string_literal: true

require "rails_helper"

describe "A rate card added to an active contract" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { organization.customers.find_by!(external_id: "join-customer") }
  let(:contract) { organization.contracts.find_by!(external_id: "join-contract") }
  let(:base_card) { contract.applied_rate_cards.joins(:rate_card).find_by!(rate_cards: {code: "base-card"}) }
  let(:started_at) { Time.utc(2026, 7, 1) }
  let(:added_at) { Time.utc(2026, 11, 10, 10) }
  let(:card_effective_date) { Date.new(2026, 9, 1) }
  let(:product_type) { "fixed" }
  let(:billing_timing) { "arrears" }
  let(:proration) { product_type == "fixed" } # Only fixed and recurring metered cards prorate.
  let(:added_card) { contract.applied_rate_cards.joins(:rate_card).find_by!(rate_cards: {code: "added-card"}) }

  around do |example|
    travel_to(Time.utc(2026, 6, 30))
    example.run
  ensure
    travel_back
  end

  before do
    stub_pdf_generation
    create_or_update_customer({external_id: "join-customer", timezone: "UTC", currency: "USD"})
    create_metric({name: "Seats", code: "seats", aggregation_type: "sum_agg", field_name: "quantity"})

    create_product("base-product", "fixed")
    create_rate_card("base-card", "base-product", billing_timing: "arrears", proration: true)
    product_params = (product_type == "metered") ? {billable_metric_code: "seats"} : {}
    create_product("added-product", product_type, **product_params)
    create_rate_card("added-card", "added-product", billing_timing:, proration:)

    api_call do
      post_with_token(organization, "/api/v2/plans", {plan: {name: "Join plan", code: "join-plan", currency: "USD"}})
    end
    api_call do
      post_with_token(organization, "/api/v2/plans/join-plan/applied_rate_cards", {applied_rate_card: {rate_card_code: "base-card", units: 1}})
    end
    travel_to(started_at + 5.minutes) do
      api_call do
        post_with_token(organization, "/api/v2/contracts", {contract: {
          code: "join-contract", external_id: "join-contract", external_customer_id: "join-customer", plan_code: "join-plan",
          started_at: started_at.iso8601
        }})
      end
    end
    [8, 9, 10, 11].each { tick(Time.utc(2026, it, 1, 0, 5)) }
  end

  def create_product(code, product_type, **params)
    api_call do
      post_with_token(organization, "/api/v2/products", {product: {name: code, code:, product_type:, **params}})
    end
  end

  def create_rate_card(code, product_code, billing_timing:, proration:)
    api_call do
      post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
        name: code, code:, product_code:, currency: "USD", billing_timing:, proration:, display_on_invoice: true,
        rates: [{
          code: "#{code}-rate", effective_from: "2026-01-01T00:00:00Z", rate_model: "standard",
          billing_interval_count: 1, billing_interval_unit: "month", rate_properties: {amount: "10"}
        }]
      }})
    end
  end

  def add_card(**params)
    start_date = card_effective_date&.iso8601
    travel_to(added_at) do
      api_call do
        post_with_token(organization, "/api/v2/contracts/join-contract/applied_rate_cards", {
          applied_rate_card: {rate_card_code: "added-card", units: 1, start_date:, **params}.compact
        })
      end
    end
  end

  def update_contract(external_id, at:, **params)
    travel_to(at) do
      api_call { put_with_token(organization, "/api/v2/contracts/#{external_id}", {contract: params}) }
    end
  end

  def tick(at)
    travel_to(at) { clock_job { Clock::ScheduleBillingOperationsJob.perform_now } }
  end

  def send_event(timestamp, quantity, sent_at: timestamp)
    travel_to(sent_at) do
      create_event({external_contract_id: "join-contract", code: "seats", timestamp: timestamp.to_i, properties: {quantity:}})
    end
  end

  def added_card_operations
    added_card.billing_operations.order(:billing_at).map { [it.target_cycle_started_at, it.billing_at, it.processed_at.present?] }
  end

  def added_card_fees
    added_card.fees.order(:created_at).map do |fee|
      [Time.zone.parse(fee.properties["from_datetime"]), fee.units, fee.amount_cents]
    end
  end

  it "bills the elapsed cycles from its start at the next tick, then the cycle in progress at its end" do
    add_card
    base_clock = base_card.reload.next_billing_at
    tick(added_at + 1.hour)

    expect(added_card_operations).to eq([
      [Time.utc(2026, 9, 1), Time.utc(2026, 10, 1), true],
      [Time.utc(2026, 10, 1), Time.utc(2026, 11, 1), true]
    ])
    expect(added_card_fees).to eq([[Time.utc(2026, 9, 1), 1, 1_000], [Time.utc(2026, 10, 1), 1, 1_000]]) # 1 unit * $10 each.
    expect(base_card.reload.next_billing_at).to eq(base_clock)
    expect(contract.reload.billing_anchor_date).to be_nil

    tick(Time.utc(2026, 12, 1, 0, 5))

    expect(added_card_operations.last).to eq([Time.utc(2026, 11, 1), Time.utc(2026, 12, 1), true])
    expect(added_card_fees.last).to eq([Time.utc(2026, 11, 1), 1, 1_000])
  end

  it "bills the elapsed cycles, then the cycle in progress up to a termination" do
    add_card
    tick(added_at + 1.hour)
    travel_to(Time.utc(2026, 11, 20)) do
      api_call { delete_with_token(organization, "/api/v2/contracts/join-contract") }
    end
    tick(Time.utc(2026, 11, 20, 1))

    expect(added_card_operations.map(&:first)).to eq([Time.utc(2026, 9, 1), Time.utc(2026, 10, 1), Time.utc(2026, 11, 1)])
    expect(added_card_fees.last).to eq([Time.utc(2026, 11, 1), 1, (1_000 * 19.fdiv(30)).round]) # Nov 1 to the Nov 20 termination: 19 of 30 days.
  end

  context "when the card starts after the contract's planned end" do
    let(:card_effective_date) { Date.new(2026, 12, 15) }

    it "stays dormant, then bills from its start once the end moves past it" do
      update_contract("join-contract", at: Time.utc(2026, 11, 5), ended_at: "2026-12-01T00:00:00Z")
      add_card
      tick(added_at + 1.hour)

      expect(added_card.reload.next_billing_at).to be_nil
      expect(added_card_operations).to eq([])

      pending "Restarting the card clocks when an active contract's end is extended is not on this branch yet"
      update_contract("join-contract", at: Time.utc(2026, 11, 20), ended_at: "2027-03-01T00:00:00Z")
      tick(Time.utc(2027, 1, 1, 0, 5))

      expect(added_card_fees).to eq([[Time.utc(2026, 12, 15), 1, (1_000 * 17.fdiv(31)).round]]) # Dec 15 to Jan 1: 17 of 31 days.
    end

    it "wakes at activation on a pending contract whose end moved past its start" do
      travel_to(added_at) do
        api_call do
          post_with_token(organization, "/api/v2/contracts", {contract: {
            code: "later-contract", external_id: "later-contract", external_customer_id: "join-customer", plan_code: "join-plan",
            started_at: "2027-01-01T00:00:00Z", ended_at: "2027-02-01T00:00:00Z"
          }})
        end
        api_call do
          post_with_token(organization, "/api/v2/contracts/later-contract/applied_rate_cards", {
            applied_rate_card: {rate_card_code: "added-card", units: 1, start_date: "2027-02-15"}
          })
        end
      end
      later_card = organization.contracts.find_by!(external_id: "later-contract").applied_rate_cards
        .joins(:rate_card).find_by!(rate_cards: {code: "added-card"})

      expect(later_card.next_billing_at).to be_nil

      update_contract("later-contract", at: Time.utc(2026, 11, 20), ended_at: "2027-06-01T00:00:00Z")
      travel_to(Time.utc(2027, 1, 1, 0, 5)) { clock_job { Clock::ActivateContractsJob.perform_now } }

      expect(later_card.reload).to have_attributes(effective_date: Date.new(2027, 2, 15), next_billing_at: Time.utc(2027, 3, 1))

      tick(Time.utc(2027, 3, 1, 0, 5))

      expect(later_card.fees.map { [Time.zone.parse(it.properties["from_datetime"]), it.amount_cents] }).to eq([[Time.utc(2027, 2, 15), 500]]) # Feb 15 to Mar 1: 14 of 28 days.
    end
  end

  context "with a free phase covering the elapsed cycles" do
    let(:rate_phases) do
      [
        {code: "free", position: 1, billing_interval_cycle_count: 2, rate_override: {rate_model: "standard", rate_properties: {amount: "0"}}},
        {code: "standard", position: 2, billing_interval_cycle_count: nil}
      ]
    end

    it "bills them at the free price, then the cycle in progress at the card's rate" do
      add_card(rate_phases:)
      tick(added_at + 1.hour)

      expect(added_card_operations.map(&:first)).to eq([Time.utc(2026, 9, 1), Time.utc(2026, 10, 1)])
      expect(added_card_fees.map(&:last)).to all(eq(0)) # The free phase counts from Sep 1 and covers Sep and Oct.

      tick(Time.utc(2026, 12, 1, 0, 5))

      expect(added_card_fees.last).to eq([Time.utc(2026, 11, 1), 1, 1_000])
    end
  end

  context "when the card starts on the day it is added" do
    let(:card_effective_date) { nil }

    it "prorates its first cycle from that day" do
      add_card

      expect(added_card.effective_date).to eq(Date.new(2026, 11, 10))

      tick(Time.utc(2026, 12, 1, 0, 5))

      expect(added_card_fees).to eq([[Time.utc(2026, 11, 10), 1, (1_000 * 21.fdiv(30)).round]]) # Nov 10 to Dec 1: 21 of 30 days.
    end
  end

  context "when the card bills in advance" do
    let(:billing_timing) { "advance" }

    it "bills the elapsed cycles and the cycle in progress at the next tick, then renews" do
      add_card
      tick(added_at + 1.hour)

      expect(added_card_operations.map(&:first)).to eq([Time.utc(2026, 9, 1), Time.utc(2026, 10, 1), Time.utc(2026, 11, 1)])
      expect(added_card_fees).to eq([
        [Time.utc(2026, 9, 1), 1, 1_000],
        [Time.utc(2026, 10, 1), 1, 1_000],
        [Time.utc(2026, 11, 1), 1, 1_000]
      ])

      tick(Time.utc(2026, 12, 1, 0, 5))

      expect(added_card_operations.map(&:first).last).to eq(Time.utc(2026, 12, 1))
    end

    context "when the card starts on the day it is added" do
      let(:card_effective_date) { nil }

      it "bills the rest of the cycle in progress at once, prorated" do
        add_card

        expect(added_card_fees).to eq([[Time.utc(2026, 11, 10), 1, (1_000 * 21.fdiv(30)).round]]) # Nov 10 to Dec 1: 21 of 30 days.
      end
    end
  end

  context "when the card starts inside the cycle in progress" do
    let(:card_effective_date) { Date.new(2026, 11, 5) }

    it "prorates its first cycle" do
      add_card
      tick(Time.utc(2026, 12, 1, 0, 5))

      expect(added_card_fees).to eq([[Time.utc(2026, 11, 5), 1, (1_000 * 26.fdiv(30)).round]]) # Nov 5 to Dec 1: 26 of 30 days.
    end

    context "without proration" do
      let(:proration) { false }

      it "bills the full cycle" do
        add_card
        tick(Time.utc(2026, 12, 1, 0, 5))

        expect(added_card_fees).to eq([[Time.utc(2026, 11, 5), 1, 1_000]])
      end
    end
  end

  context "when the card starts after it was added" do
    let(:card_effective_date) { Date.new(2026, 12, 15) }

    it "bills nothing before its start" do
      add_card
      tick(Time.utc(2026, 12, 1, 0, 5))
      tick(Time.utc(2026, 12, 15, 0, 5))

      expect(added_card_operations).to eq([])

      tick(Time.utc(2027, 1, 1, 0, 5))

      expect(added_card_operations).to eq([[Time.utc(2026, 12, 15), Time.utc(2027, 1, 1), true]])
      expect(added_card_fees).to eq([[Time.utc(2026, 12, 15), 1, (1_000 * 17.fdiv(31)).round]]) # Dec 15 to Jan 1: 17 of 31 days.
    end

    it "lets the contract be terminated before the card starts, without billing it" do
      add_card
      travel_to(Time.utc(2026, 12, 1, 12)) do
        api_call { delete_with_token(organization, "/api/v2/contracts/join-contract") }
      end

      expect(contract.reload).to be_terminated
      expect(added_card_operations).to eq([])
      expect(added_card.reload.next_billing_at).to be_nil
    end
  end

  context "with a metered card billed in arrears" do
    let(:product_type) { "metered" }

    it "bills the usage of each elapsed cycle from its start" do
      send_event(Time.utc(2026, 8, 20), 4)
      send_event(Time.utc(2026, 9, 20), 7)
      send_event(Time.utc(2026, 10, 20), 2)
      add_card
      send_event(Time.utc(2026, 11, 15), 3)
      tick(added_at + 1.hour)

      expect(added_card_fees).to eq([[Time.utc(2026, 9, 1), 7, 7_000], [Time.utc(2026, 10, 1), 2, 2_000]]) # Sep and Oct events: 7 * $10, 2 * $10; Aug is before its start.

      tick(Time.utc(2026, 12, 1, 0, 5))

      expect(added_card_fees.last).to eq([Time.utc(2026, 11, 1), 3, 3_000])
    end
  end

  context "with a metered card billed in advance" do
    let(:product_type) { "metered" }
    let(:billing_timing) { "advance" }

    # Advance usage is billed when an event is received, as on a contract created with a past
    # start: events received before the card existed are not replayed.
    it "bills the events received once it is added, an elapsed cycle's included" do
      send_event(Time.utc(2026, 9, 20), 7)
      send_event(Time.utc(2026, 11, 3), 2)
      add_card
      send_event(Time.utc(2026, 10, 20), 5, sent_at: added_at + 1.hour)
      send_event(Time.utc(2026, 11, 12), 3)
      tick(added_at + 2.hours)

      expect(added_card_operations).to eq([])
      expect(added_card_fees).to eq([[Time.utc(2026, 10, 1), 5, 5_000], [Time.utc(2026, 11, 1), 3, 3_000]]) # 5 * $10 and 3 * $10.
    end

    context "when the card starts after the contract's planned end" do
      let(:card_effective_date) { Date.new(2026, 12, 15) }

      before do
        update_contract("join-contract", at: Time.utc(2026, 11, 5), ended_at: "2026-12-14T23:59:00Z")
        add_card
      end

      it "leaves it out of current usage and ignores its events received before the termination" do
        travel_to(Time.utc(2026, 11, 20)) do
          api_call { get_with_token(organization, "/api/v2/contracts/join-contract/current_usage", {apply_taxes: false}) }
        end
        send_event(Time.utc(2026, 12, 15, 0, 1), 3)

        expect(added_card_fees).to eq([])
      end
    end
  end
end
