# frozen_string_literal: true

require "rails_helper"

describe "Change whether a contract follows its plan through API v2" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:started_at) { Time.utc(2027, 2, 1) }

  before do
    travel_to(Time.utc(2027, 1, 15))
    create_or_update_customer({external_id: "cust", currency: "USD"})

    {"access" => "625", "usage" => "10", "extra" => "5", "support" => "50"}.each do |code, amount|
      api_call { post_with_token(organization, "/api/v2/products", {product: {name: code, code:, product_type: "fixed"}}) }
      api_call do
        post_with_token(organization, "/api/v2/rate_cards", {rate_card: {
          name: code, code:, product_code: code, currency: "USD", billing_timing: "advance", proration: false,
          rates: [{code: "r1", rate_model: "standard", billing_interval_unit: "month", rate_properties: {amount:}}]
        }})
      end
    end

    api_call { post_with_token(organization, "/api/v2/plans", {plan: {name: "Pro", code: "pro", currency: "USD"}}) }
    add_card("plans/pro", "access")
    add_card("plans/pro", "usage")
  end

  def create_contract(params)
    api_call do
      post_with_token(organization, "/api/v2/contracts", {contract: {
        external_id: "ctr", code: "default", external_customer_id: "cust", started_at: started_at.iso8601, **params
      }})
    end
  end

  def update_contract(params)
    api_call { put_with_token(organization, "/api/v2/contracts/ctr", {contract: params}) }
  end

  def contract_fields
    contract = api_call { get_with_token(organization, "/api/v2/contracts/ctr") }[:contract]
    contract.slice(:plan_code, :sync_from_plan, :status, :started_at).symbolize_keys
  end

  def add_card(owner, code)
    api_call { post_with_token(organization, "/api/v2/#{owner}/applied_rate_cards", {applied_rate_card: {rate_card_code: code, units: "1"}}) }
  end

  def remove_contract_card(code)
    api_call { delete_with_token(organization, "/api/v2/contracts/ctr/applied_rate_cards/#{code}") }
  end

  def negotiate_price(code, amount)
    api_call do
      put_with_token(organization, "/api/v2/contracts/ctr/applied_rate_cards/#{code}/rate_phases/default", {rate_phase: {
        rate_override: {rate_model: "standard", billing_interval_unit: "month", billing_interval_count: 1, rate_properties: {amount:}}
      }})
    end
  end

  # Each rate card of the contract with its negotiated price, nil for the price of the rate card: {code => price}.
  def contract_prices
    cards = api_call { get_with_token(organization, "/api/v2/contracts/ctr/applied_rate_cards") }[:applied_rate_cards]

    cards.pluck(:rate_card_code).index_with do |code|
      phases = api_call { get_with_token(organization, "/api/v2/contracts/ctr/applied_rate_cards/#{code}/rate_phases") }[:rate_phases]
      phases.sole.dig(:rate_override, :rate_properties, :amount)
    end
  end

  {"draft" => {status: "draft"}, "pending" => {}}.each do |status, status_params|
    context "when the contract is #{status}" do
      let(:unchanged) { {plan_code: "pro", status:, started_at: "2027-02-01T00:00:00.000000Z"} }

      before do
        create_contract({plan_code: "pro", **status_params})
        negotiate_price("access", "811")
        remove_contract_card("usage")
        add_card("contracts/ctr", "extra")
      end

      it "keeps its edits until it follows its plan again, then takes the plan's current rate cards" do
        edited = {"access" => "811", "extra" => nil}

        # Resending the current value resets nothing.
        update_contract({sync_from_plan: true})
        expect(contract_prices).to eq(edited)

        update_contract({sync_from_plan: false})
        expect(contract_fields).to eq(unchanged.merge(sync_from_plan: false))
        expect(contract_prices).to eq(edited)

        # A plan change doesn't reach it.
        add_card("plans/pro", "support")
        expect(contract_prices).to eq(edited)

        # The negotiated price and the added card go, the removed one comes back.
        update_contract({sync_from_plan: true})
        expect(contract_fields).to eq(unchanged.merge(sync_from_plan: true))
        expect(contract_prices).to eq("access" => nil, "usage" => nil, "support" => nil)

        expect(BillingOperation.count).to eq(0)
        expect(Invoice.count).to eq(0)
      end
    end
  end

  context "when the contract stopped following its plan before it is published" do
    before do
      create_contract({plan_code: "pro", status: "draft"})
      negotiate_price("access", "800")
      remove_contract_card("usage")
      update_contract({sync_from_plan: false})
      add_card("plans/pro", "support")
    end

    it "bills its own rate cards only" do
      travel_to(started_at + 1.hour)
      api_call { post_with_token(organization, "/api/v2/contracts/ctr/publish", {}) }

      expect(contract_fields).to include(status: "active", sync_from_plan: false)
      expect(Invoice.sole.fees.map { [it.rate_card_rate.rate_card.code, it.amount_cents] }).to eq([["access", 800_00]])
    end
  end

  context "when a contract without a plan gets one" do
    before do
      create_contract({status: "draft"})
      add_card("contracts/ctr", "extra")
    end

    {{} => true, {sync_from_plan: true} => true, {sync_from_plan: false} => false}.each do |params, sync_from_plan|
      it "replaces its rate cards with the plan's and sets sync_from_plan to #{sync_from_plan} with #{params}" do
        update_contract({plan_code: "pro", **params})

        expect(contract_fields).to include(plan_code: "pro", sync_from_plan:, status: "draft")
        expect(contract_prices).to eq("access" => nil, "usage" => nil)
      end
    end
  end
end
