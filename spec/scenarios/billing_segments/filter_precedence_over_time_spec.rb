# frozen_string_literal: true

require "rails_helper"

# A product priced per filter bills an event on one filter only: the one the contract prices
# when the event happens, then the most specific one. Here the broad filter is region "eu" and
# the narrow one region "eu" and tier "gold", so a gold event in the eu matches both.
describe "Overlapping product filters priced over time" do
  # Bills as the hourly clock does: due operations are persisted first, then processed.
  def bill_due_operations(timestamp)
    travel_to(timestamp) do
      clock_job { BillingOperations::ScheduleJob.perform_now(customer.id) }
    end
  end

  def send_usage(at:, units:, tier:, sent_at: at)
    travel_to(sent_at) do
      create_event({external_contract_id: contract.external_id, code: billable_metric.code, timestamp: at.to_i,
        properties: {"units" => units.to_s, "region" => "eu", "tier" => tier}})
    end
  end

  def attach(rate_card, effective_date:, rate_from: started_at, billing_timezone: nil)
    RateCardRates::CreateService.call!(rate_card:, params: {
      code: "#{rate_card.code}-rate", effective_from: rate_from, rate_model: :standard,
      rate_properties: {"amount" => "1"}, billing_interval_unit: :month, billing_interval_count: 1
    })
    card = create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:, billing_timezone:,
      billing_anchor_date: started_at.to_date)
    ContractRateCards::ResetBillingClockService.call!(contract_rate_card: card)
    card
  end

  def add_to_contract(rate_card, at:, **params)
    travel_to(at) do
      api_call do
        post_with_token(organization, "/api/v2/contracts/#{contract.external_id}/applied_rate_cards",
          {applied_rate_card: {rate_card_code: rate_card.code, **params}})
      end
    end
  end

  def create_rate(rate_card)
    RateCardRates::CreateService.call!(rate_card:, params: {
      code: "#{rate_card.code}-rate", effective_from: started_at, rate_model: :standard,
      rate_properties: {"amount" => "1"}, billing_interval_unit: :month, billing_interval_count: 1
    })
  end

  def units_by_filter(from:)
    Fee.where(contract:, fee_type: :product).where(created_at: from..)
      .map { [it.contract_rate_card.rate_card.product_filter_id, it.units] }
      .sort_by { |filter_id, _| (filter_id == broad_filter.id) ? 0 : 1 }
  end

  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, currency: "USD", timezone: "UTC") }
  let(:started_at) { Time.zone.parse("2026-10-01 00:00:00") }
  let(:contract) do
    create(:contract, organization:, customer:, started_at:, billing_entity: customer.billing_entity)
  end
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :sum_agg, field_name: "units") }
  let(:region) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }
  let(:tier) { create(:billable_metric_filter, billable_metric:, key: "tier", values: %w[gold silver]) }
  let(:product) { create(:product, organization:, billable_metric:) }
  let(:broad_filter) { create(:product_filter, organization:, product:) }
  let(:narrow_filter) { create(:product_filter, organization:, product:) }
  let(:broad_rate_card) do
    create(:rate_card, organization:, product:, product_filter: broad_filter, currency: "USD", billing_timing: :arrears)
  end
  let(:narrow_rate_card) do
    create(:rate_card, organization:, product:, product_filter: narrow_filter, currency: "USD", billing_timing: :arrears)
  end

  before do
    create(:product_filter_value, organization:, product_filter: broad_filter, billable_metric_filter: region, value: "eu")
    create(:product_filter_value, organization:, product_filter: narrow_filter, billable_metric_filter: region, value: "eu")
    create(:product_filter_value, organization:, product_filter: narrow_filter, billable_metric_filter: tier, value: "gold")
  end

  context "when the narrow filter's card starts after the cycle has started" do
    before do
      travel_to(started_at) { attach(broad_rate_card, effective_date: started_at.to_date) }
      travel_to(started_at) { attach(narrow_rate_card, effective_date: Date.new(2026, 10, 10)) }

      send_usage(at: Time.zone.parse("2026-10-05 12:00"), units: 10, tier: "gold")
      send_usage(at: Time.zone.parse("2026-10-15 12:00"), units: 20, tier: "gold")
      send_usage(at: Time.zone.parse("2026-10-20 12:00"), units: 5, tier: "silver")
    end

    it "bills gold usage on the broad card until the narrow card starts" do
      bill_due_operations(Time.zone.parse("2026-11-01 01:00"))

      # Broad: 10 gold units of Oct 5, before the narrow card starts, plus 5 silver units.
      # Narrow: 20 gold units of Oct 15.
      expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 10 + 5], [narrow_filter.id, 20]])
    end
  end

  context "when a Tokyo card starts pricing the narrow filter during the second cycle of a UTC card" do
    let(:handoff) { Time.utc(2026, 11, 9, 15) } # Nov 10 at midnight in Tokyo

    before do
      travel_to(started_at) do
        attach(broad_rate_card, effective_date: started_at.to_date, billing_timezone: "UTC")
        attach(narrow_rate_card, effective_date: Date.new(2026, 11, 10), billing_timezone: "Asia/Tokyo")
      end

      bill_due_operations(Time.utc(2026, 11, 1, 1))
      send_usage(at: handoff - 1.second, units: 10, tier: "gold")
      send_usage(at: handoff, units: 20, tier: "gold")
    end

    it "bills the event before Tokyo midnight on the broad card and the boundary event only on the narrow card" do
      bill_due_operations(Time.utc(2026, 12, 1, 1))

      expect(units_by_filter(from: Time.utc(2026, 12, 1))).to eq([[broad_filter.id, 10], [narrow_filter.id, 20]])
    end
  end

  context "when only the broad filter is priced, in a later cycle" do
    before do
      narrow_filter
      travel_to(started_at) { attach(broad_rate_card, effective_date: started_at.to_date) }

      send_usage(at: Time.zone.parse("2026-10-05 12:00"), units: 10, tier: "gold")
      send_usage(at: Time.zone.parse("2026-11-05 12:00"), units: 20, tier: "gold")
      send_usage(at: Time.zone.parse("2026-11-20 12:00"), units: 5, tier: "silver")
    end

    it "keeps billing gold usage on the broad card" do
      bill_due_operations(Time.zone.parse("2026-11-01 01:00"))
      expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 10]])

      bill_due_operations(Time.zone.parse("2026-12-01 01:00"))
      expect(units_by_filter(from: Time.zone.parse("2026-12-01"))).to eq([[broad_filter.id, 20 + 5]])
    end
  end

  context "when both filters are priced from the start, in a later cycle" do
    before do
      travel_to(started_at) do
        attach(broad_rate_card, effective_date: started_at.to_date)
        attach(narrow_rate_card, effective_date: started_at.to_date)
      end

      send_usage(at: Time.zone.parse("2026-11-05 12:00"), units: 20, tier: "gold")
      send_usage(at: Time.zone.parse("2026-11-20 12:00"), units: 5, tier: "silver")
    end

    it "bills gold usage on the narrow card" do
      bill_due_operations(Time.zone.parse("2026-11-01 01:00"))
      bill_due_operations(Time.zone.parse("2026-12-01 01:00"))

      expect(units_by_filter(from: Time.zone.parse("2026-12-01"))).to eq([[broad_filter.id, 5], [narrow_filter.id, 20]])
    end
  end

  context "when a new version of the narrow card takes over before its first rate, billed in advance" do
    let(:broad_rate_card) do
      create(:rate_card, organization:, product:, product_filter: broad_filter, currency: "USD", billing_timing: :advance)
    end
    let(:narrow_rate_card) do
      create(:rate_card, organization:, product:, product_filter: narrow_filter, currency: "USD", billing_timing: :advance)
    end
    let(:new_narrow_rate_card) do
      create(:rate_card, organization:, product:, product_filter: narrow_filter, currency: "USD", billing_timing: :advance)
    end

    before do
      travel_to(started_at) do
        attach(broad_rate_card, effective_date: started_at.to_date)
        attach(narrow_rate_card, effective_date: started_at.to_date)
        attach(new_narrow_rate_card, effective_date: Date.new(2026, 10, 10), rate_from: Time.zone.parse("2026-10-20 00:00"))
      end

      send_usage(at: Time.zone.parse("2026-10-05 12:00"), units: 10, tier: "gold")
      send_usage(at: Time.zone.parse("2026-10-15 12:00"), units: 20, tier: "gold")
      send_usage(at: Time.zone.parse("2026-10-25 12:00"), units: 5, tier: "gold")
    end

    it "bills the gold usage of the gap on the broad card" do
      # Narrow: 10 gold units of Oct 5 on the first version, 5 of Oct 25 on the new one from its first rate.
      # Broad: 20 gold units of Oct 15, while the new version has no rate yet.
      expect(units_by_filter(from: started_at)).to contain_exactly([broad_filter.id, 20], [narrow_filter.id, 10], [narrow_filter.id, 5])
    end
  end

  # A card added to an active contract prices the events of its filter from its addition: those
  # received earlier stay with the broad filter, which billed them already or bills them at its close.
  context "when the narrow filter's card is added to the active contract during the day" do
    before do
      travel_to(started_at) { attach(broad_rate_card, effective_date: started_at.to_date) }
      create_rate(narrow_rate_card)

      send_usage(at: Time.zone.parse("2026-10-10 09:00"), units: 10, tier: "gold")
      send_usage(at: Time.zone.parse("2026-10-10 10:00"), units: 5, tier: "silver")
      add_to_contract(narrow_rate_card, at: Time.zone.parse("2026-10-10 12:00"))
      send_usage(at: Time.zone.parse("2026-10-10 13:00"), units: 3, tier: "gold")
      bill_due_operations(Time.zone.parse("2026-11-01 01:00"))
    end

    context "when the narrow card bills in advance" do
      let(:narrow_rate_card) do
        create(:rate_card, organization:, product:, product_filter: narrow_filter, currency: "USD", billing_timing: :advance)
      end

      it "bills the morning's gold usage on the broad card" do
        expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 10 + 5], [narrow_filter.id, 3]])
      end
    end

    context "when the broad card bills in advance" do
      let(:broad_rate_card) do
        create(:rate_card, organization:, product:, product_filter: broad_filter, currency: "USD", billing_timing: :advance)
      end

      it "bills the morning's gold usage once" do
        expect(units_by_filter(from: started_at)).to contain_exactly([broad_filter.id, 10], [broad_filter.id, 5], [narrow_filter.id, 3])
      end
    end
  end

  context "when the narrow filter's card is added to the active contract with a start before an invoiced cycle" do
    before do
      travel_to(started_at) { attach(broad_rate_card, effective_date: started_at.to_date) }
      create_rate(narrow_rate_card)

      send_usage(at: Time.zone.parse("2026-10-05 12:00"), units: 10, tier: "gold")
      send_usage(at: Time.zone.parse("2026-10-20 12:00"), units: 5, tier: "silver")
      bill_due_operations(Time.zone.parse("2026-11-01 01:00"))
    end

    it "bills the invoiced gold usage once" do
      expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 10 + 5]])
      expect(Invoice.where(customer:).sole).to be_finalized

      add_to_contract(narrow_rate_card, at: Time.zone.parse("2026-11-10 10:00"), start_date: "2026-10-01")
      bill_due_operations(Time.zone.parse("2026-11-10 11:00"))

      # The 10 gold units of Oct 5 are already on the broad card's finalized October invoice.
      expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 10 + 5]])
    end
  end

  context "when the narrow filter's card is added to the active contract with a past start and no card priced its usage" do
    before do
      create_rate(narrow_rate_card)

      send_usage(at: Time.zone.parse("2026-10-05 12:00"), units: 10, tier: "gold")
      send_usage(at: Time.zone.parse("2026-10-20 12:00"), units: 5, tier: "silver")
    end

    it "bills its usage from its start" do
      add_to_contract(narrow_rate_card, at: Time.zone.parse("2026-11-10 10:00"), start_date: "2026-10-01")
      bill_due_operations(Time.zone.parse("2026-11-10 11:00"))

      # October's 10 gold units, which no card billed; the silver ones match no priced filter.
      expect(units_by_filter(from: started_at)).to eq([[narrow_filter.id, 10]])
    end
  end

  context "when only the broad filter's card is added to the active contract" do
    before do
      narrow_filter
      create_rate(broad_rate_card)

      send_usage(at: Time.zone.parse("2026-10-05 12:00"), units: 10, tier: "gold")
      send_usage(at: Time.zone.parse("2026-10-20 12:00"), units: 5, tier: "silver")
      send_usage(at: Time.zone.parse("2026-11-10 09:00"), units: 7, tier: "gold")
    end

    it "bills the gold usage from its past start, as no card prices the narrow filter" do
      add_to_contract(broad_rate_card, at: Time.zone.parse("2026-11-10 10:00"), start_date: "2026-10-01")
      bill_due_operations(Time.zone.parse("2026-11-10 11:00"))

      expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 10 + 5]])

      bill_due_operations(Time.zone.parse("2026-12-01 01:00"))

      expect(units_by_filter(from: Time.zone.parse("2026-12-01"))).to eq([[broad_filter.id, 7]])
    end

    it "bills the gold usage of its first day received before it was added" do
      add_to_contract(broad_rate_card, at: Time.zone.parse("2026-11-10 10:00"))
      bill_due_operations(Time.zone.parse("2026-12-01 01:00"))

      expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 7]])
    end

    it "bills it once when the narrow filter's card is added later with the same past start" do
      create_rate(narrow_rate_card)
      add_to_contract(broad_rate_card, at: Time.zone.parse("2026-11-10 10:00"), start_date: "2026-10-01")
      bill_due_operations(Time.zone.parse("2026-11-10 11:00"))
      add_to_contract(narrow_rate_card, at: Time.zone.parse("2026-11-12 10:00"), start_date: "2026-10-01")
      send_usage(at: Time.zone.parse("2026-11-13 12:00"), units: 3, tier: "gold")
      bill_due_operations(Time.zone.parse("2026-11-13 13:00"))

      expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 10 + 5]])

      bill_due_operations(Time.zone.parse("2026-12-01 01:00"))

      # The narrow card prices the gold units received since it was added on Nov 12.
      expect(units_by_filter(from: Time.zone.parse("2026-12-01"))).to eq([[broad_filter.id, 7], [narrow_filter.id, 3]])
    end

    context "when the narrow filter's card, billed in advance, was added just before" do
      let(:narrow_rate_card) do
        create(:rate_card, organization:, product:, product_filter: narrow_filter, currency: "USD", billing_timing: :advance)
      end

      it "bills the past gold usage, which the advance card doesn't replay" do
        create_rate(narrow_rate_card)
        add_to_contract(narrow_rate_card, at: Time.zone.parse("2026-11-10 10:00"), start_date: "2026-10-01")
        add_to_contract(broad_rate_card, at: Time.zone.parse("2026-11-10 10:01"), start_date: "2026-10-01")
        bill_due_operations(Time.zone.parse("2026-11-10 11:00"))

        expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 10 + 5]])
      end
    end
  end

  # The card that owns an event is the one pricing its filter at the event's timestamp, not at its receipt.
  context "when an event dated before the narrow filter's card was added is received after it" do
    let(:narrow_rate_card) do
      create(:rate_card, organization:, product:, product_filter: narrow_filter, currency: "USD", billing_timing: :advance)
    end

    before do
      travel_to(started_at) { attach(broad_rate_card, effective_date: started_at.to_date) }
      create_rate(narrow_rate_card)
      send_usage(at: Time.zone.parse("2026-10-20 12:00"), units: 5, tier: "silver")
      bill_due_operations(Time.zone.parse("2026-11-01 01:00"))
      add_to_contract(narrow_rate_card, at: Time.zone.parse("2026-11-10 12:00"), start_date: "2026-10-01")
    end

    it "bills it on the broad card while its cycle is open" do
      send_usage(at: Time.zone.parse("2026-11-05 12:00"), units: 10, tier: "gold", sent_at: Time.zone.parse("2026-11-10 13:00"))
      bill_due_operations(Time.zone.parse("2026-12-01 01:00"))

      expect(units_by_filter(from: Time.zone.parse("2026-11-10"))).to eq([[broad_filter.id, 10]])
    end

    it "leaves it unbilled once the broad card's invoice is finalized, as any late event" do
      send_usage(at: Time.zone.parse("2026-10-10 12:00"), units: 10, tier: "gold", sent_at: Time.zone.parse("2026-11-10 13:00"))
      bill_due_operations(Time.zone.parse("2026-12-01 01:00"))

      expect(units_by_filter(from: started_at)).to eq([[broad_filter.id, 5]])
    end
  end
end
