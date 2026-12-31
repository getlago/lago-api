# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Usage before a contract's start time" do
  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, currency: "USD", timezone: "Europe/Paris") }
  # 14:00 in Paris; the card's day starts at local midnight, Jan 14 23:00 UTC.
  let(:started_at) { Time.zone.parse("2027-01-15 13:00:00") }
  let(:local_midnight) { Time.zone.parse("2027-01-14 23:00:00") }
  let(:contract) do
    create(:contract, organization:, customer:, started_at:, billing_entity: customer.billing_entity)
  end
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :sum_agg, field_name: "units") }
  let(:product) { create(:product, organization:, billable_metric:) }
  let(:billing_timing) { :arrears }
  let(:rate_card) do
    create(:rate_card, organization:, product:, currency: "USD", billing_timing:, proration: false)
  end
  let(:card) do
    create(:contract_rate_card, organization:, contract:, rate_card:,
      effective_date: Date.new(2027, 1, 15), billing_anchor_date: Date.new(2027, 1, 15))
  end

  before do
    stub_pdf_generation
    travel_to(started_at) do
      RateCardRates::CreateService.call!(rate_card:, params: {
        code: "usage-rate", effective_from: local_midnight, rate_model: :standard,
        rate_properties: {"amount" => "1"}, billing_interval_unit: :month, billing_interval_count: 1
      })
      ContractRateCards::ResetBillingClockService.call!(contract_rate_card: card)
    end

    # 10:00, 14:00 and 16:00 in Paris.
    [Time.zone.parse("2027-01-15 09:00:00"), started_at, Time.zone.parse("2027-01-15 15:00:00")].each do |event_at|
      travel_to(event_at + 1.minute) do
        create_event({external_contract_id: contract.external_id, code: billable_metric.code,
          timestamp: event_at.to_i, properties: {"units" => "1"}}, perform_jobs: false)
        perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob])
      end
    end
  end

  it "excludes the event before the contract's start from current usage" do
    usage = Contracts::CurrentUsageService.call!(contract:, timestamp: Time.zone.parse("2027-01-15 16:00:00"))

    expect(usage.amount_cents).to eq(200) # 2 units at $1: the 13:00 and 15:00 UTC events
  end

  it "invoices only the usage from the contract's start" do
    # The first cycle closes at local midnight on Feb 15, Feb 14 23:00 UTC.
    travel_to(Time.zone.parse("2027-02-14 23:05:00")) do
      BillingOperations::ScheduleService.call!(customer:, timestamp: Time.current)
      BillingOperations::ProcessService.call!(customer:, timestamp: Time.current)
    end

    fee = Fee.where(contract:, fee_type: :product).sole
    expect(fee).to have_attributes(units: 2, amount_cents: 200)
    expect(fee.properties.fetch("charges_from_datetime")).to eq(started_at.iso8601(6))
  end

  context "when the rate changes on the first day, before the contract's start" do
    before do
      travel_to(started_at) do
        RateCardRates::CreateService.call!(rate_card:, params: {
          code: "new-rate", effective_from: started_at - 2.hours, rate_model: :standard,
          rate_properties: {"amount" => "3"}, billing_interval_unit: :month, billing_interval_count: 1
        })
      end
    end

    it "bills nothing for the segment that ends before the contract's start" do
      usage = Contracts::CurrentUsageService.call!(contract:, timestamp: Time.zone.parse("2027-01-15 16:00:00"))

      expect(usage.amount_cents).to eq(600) # 2 units at $3, none at the $1 rate in force until 11:00 UTC
    end
  end

  context "when the card bills in advance" do
    let(:billing_timing) { :advance }

    it "charges no fee for the event before the contract's start" do
      fees = Fee.where(contract:, fee_type: :product).order(:created_at)

      expect(fees.map(&:units)).to eq([1, 1])
      expect(fees.map(&:amount_cents)).to eq([100, 100])
    end
  end
end
