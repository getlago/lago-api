# frozen_string_literal: true

require "rails_helper"

RSpec.describe DailyUsages::ComputeContractService do
  subject(:result) { described_class.call(contract:, timestamp:) }

  let(:organization) { create(:organization, feature_flags: [:product_catalog]) }
  let(:customer) { create(:customer, organization:, timezone: "UTC", currency: "EUR") }
  let(:contract) { create(:contract, organization:, customer:, started_at: Time.zone.parse("2027-01-01")) }
  let(:billable_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
  let(:product) { create(:product, :metered, organization:, billable_metric:) }
  let(:product_filter) { nil }
  let(:rate_card) { create(:rate_card, organization:, product:, product_filter:, currency: "EUR") }
  let(:billing_scope) { "cycle" }
  let(:contract_rate_card) do
    create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:,
      effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
  end
  let(:timestamp) { Time.zone.parse("2027-02-11 00:05:00") }
  let(:event_timestamps) { [Time.zone.parse("2027-02-05 10:00:00"), Time.zone.parse("2027-02-10 10:00:00")] }
  let(:opening_rate_model) { "standard" }
  let(:opening_rate_properties) { {"amount" => "2"} }

  before do
    contract_rate_card
    create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-01-01"),
      rate_model: opening_rate_model, rate_properties: opening_rate_properties)

    event_timestamps.each { |event_timestamp| create_event(event_timestamp) }
  end

  def create_event(event_timestamp, properties: {})
    create(:event, organization:, customer:, external_subscription_id: contract.external_id,
      code: billable_metric.code, timestamp: event_timestamp, properties:)
  end

  it "records the usage of the metered card on the previous day" do
    expect { result }.to change(DailyUsage, :count).by(1)

    daily_usage = result.daily_usages.sole.reload
    expect(daily_usage).to have_attributes(
      organization_id: organization.id,
      customer_id: customer.id,
      subscription_id: nil,
      external_subscription_id: nil,
      contract_id: contract.id,
      contract_rate_card_id: contract_rate_card.id,
      external_contract_id: contract.external_id,
      usage_date: Date.new(2027, 2, 10),
      from_datetime: Time.zone.parse("2027-02-01"),
      to_datetime: BillingSegment.inclusive_end(Time.zone.parse("2027-03-01")),
      refreshed_at: timestamp
    )
    expect(daily_usage.usage).to eq(
      "from_datetime" => "2027-02-01T00:00:00.000Z",
      "to_datetime" => "2027-02-28T23:59:59.999Z",
      "issuing_date" => "2027-03-01",
      "currency" => "EUR",
      "amount_cents" => 400, # 2 events at 2 EUR
      "total_amount_cents" => 400,
      "taxes_amount_cents" => 0,
      "lago_invoice_id" => nil,
      "charges_usage" => [
        {
          "units" => "2.0",
          "total_aggregated_units" => "2.0",
          "events_count" => 2,
          "amount_cents" => 400,
          "amount_currency" => "EUR",
          "pricing_unit_details" => nil,
          "contract_rate_card" => {"lago_id" => contract_rate_card.id},
          "rate_card" => {"lago_id" => rate_card.id, "code" => rate_card.code, "rate_model" => "standard"},
          "product" => {"lago_id" => product.id, "code" => product.code},
          "product_filter" => nil,
          "billable_metric" => {
            "lago_id" => billable_metric.id,
            "name" => billable_metric.name,
            "code" => billable_metric.code,
            "aggregation_type" => "count_agg"
          },
          "filters" => [],
          "grouped_usage" => []
        }
      ]
    )
    expect(daily_usage.usage_diff).to eq(daily_usage.usage)
  end

  context "with a card on a product filter" do
    let(:billable_metric_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }
    let(:product_filter) do
      create(:product_filter, organization:, product:, code: "eu").tap do |filter|
        create(:product_filter_value, organization:, product_filter: filter, billable_metric_filter:, value: "eu")
      end
    end
    let(:event_timestamps) { [] }

    before do
      create_event(Time.zone.parse("2027-02-05 10:00:00"), properties: {"region" => "eu"})
      create_event(Time.zone.parse("2027-02-10 10:00:00"), properties: {"region" => "us"})
    end

    it "records the usage of the filter, with its values" do
      daily_usage = result.daily_usages.sole.reload

      expect(daily_usage.usage).to eq(
        "from_datetime" => "2027-02-01T00:00:00.000Z",
        "to_datetime" => "2027-02-28T23:59:59.999Z",
        "issuing_date" => "2027-03-01",
        "currency" => "EUR",
        "amount_cents" => 200, # the eu event at 2 EUR, the us one is outside the filter
        "total_amount_cents" => 200,
        "taxes_amount_cents" => 0,
        "lago_invoice_id" => nil,
        "charges_usage" => [
          {
            "units" => "1.0",
            "total_aggregated_units" => "1.0",
            "events_count" => 1,
            "amount_cents" => 200,
            "amount_currency" => "EUR",
            "pricing_unit_details" => nil,
            "contract_rate_card" => {"lago_id" => contract_rate_card.id},
            "rate_card" => {"lago_id" => rate_card.id, "code" => rate_card.code, "rate_model" => "standard"},
            "product" => {"lago_id" => product.id, "code" => product.code},
            "product_filter" => {"lago_id" => product_filter.id, "code" => "eu", "values" => {"region" => ["eu"]}},
            "billable_metric" => {
              "lago_id" => billable_metric.id,
              "name" => billable_metric.name,
              "code" => billable_metric.code,
              "aggregation_type" => "count_agg"
            },
            "filters" => [],
            "grouped_usage" => []
          }
        ]
      )
    end
  end

  context "when a previous day of the same window was recorded" do
    let(:event_timestamps) { [Time.zone.parse("2027-02-05 10:00:00")] }

    before do
      described_class.call!(contract:, timestamp: Time.zone.parse("2027-02-06 00:05:00"))
      create_event(Time.zone.parse("2027-02-10 10:00:00"))
    end

    it "records the difference with that day" do
      daily_usage = result.daily_usages.sole.reload

      expect(daily_usage.usage["amount_cents"]).to eq(400)
      expect(daily_usage.usage_diff).to include("amount_cents" => 200, "total_amount_cents" => 200) # 400 - 200 on Feb 5
      expect(daily_usage.usage_diff["charges_usage"].sole).to include(
        "units" => "1.0", "events_count" => 1, "amount_cents" => 200,
        "contract_rate_card" => {"lago_id" => contract_rate_card.id}
      )
    end
  end

  context "when the day was already recorded" do
    before do
      described_class.call!(contract:, timestamp:)
      allow(Contracts::CurrentUsageService).to receive(:call).and_call_original
    end

    it "skips computing usage" do
      expect { result }.not_to change(DailyUsage, :count)
      expect(result.daily_usages).to eq([])
      expect(Contracts::CurrentUsageService).not_to have_received(:call)
    end
  end

  context "when another run commits during pricing", transaction: false do
    let(:billing_scope) { "segment" }
    let(:rate_card) { create(:rate_card, :advance, organization:, product:, product_filter:, currency: "EUR") }
    let(:boundary) { Time.utc(2027, 2, 10, 6) }
    let(:competing_timestamp) { timestamp + 1.hour }
    let(:competing_rows) { [] }
    let(:pricing_lock_counts) { [] }
    let(:held_advisory_locks) do
      "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted AND pid = pg_backend_pid()"
    end

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: boundary, rate_properties: {"amount" => "3"})
      create_event(boundary - 2.hours)

      competing_run_started = false
      allow(Contracts::CurrentUsageService).to receive(:call).and_wrap_original do |compute, **args|
        pricing_lock_counts << ApplicationRecord.uncached { ApplicationRecord.connection.select_value(held_advisory_locks) }
        usage = compute.call(**args)

        # The outer run has passed the early dedup check but has not yet written any rows.
        unless competing_run_started
          competing_run_started = true
          competing_rows.concat(described_class.call!(contract:, timestamp: competing_timestamp).daily_usages)
        end

        usage
      end
    end

    it "keeps both windows from the competing run without writing either twice" do
      expect(result.daily_usages).to eq([])
      expect(pricing_lock_counts).to all(eq(0))

      persisted_rows = contract.daily_usages.where(contract_rate_card:, usage_date: Date.new(2027, 2, 10)).order(:from_datetime)
      expect(persisted_rows.to_a).to eq(competing_rows.sort_by(&:from_datetime))
      expect(persisted_rows.map { it.usage.fetch("amount_cents") }).to eq([400, 300]) # Two events at 2 EUR, one at 3 EUR.
    end

    context "when the competing run records an earlier day" do
      let(:competing_timestamp) { Time.utc(2027, 2, 6, 0, 5) }

      it "deducts the newly persisted usage only from its matching window" do
        ended, started = result.daily_usages.map(&:reload).sort_by(&:from_datetime)

        expect(pricing_lock_counts).to all(eq(0))
        expect(competing_rows.sole.usage.fetch("amount_cents")).to eq(200) # The Feb 5 event at 2 EUR.
        expect(ended.to_datetime).to eq(BillingSegment.inclusive_end(boundary))
        expect(ended.usage.fetch("amount_cents")).to eq(400) # The Feb 5 and Feb 10 04:00 events at 2 EUR.
        expect(ended.usage_diff.fetch("amount_cents")).to eq(200) # 400 - 200 on Feb 5.
        expect(started.from_datetime).to eq(boundary)
        expect(started.usage_diff).to eq(started.usage)
      end
    end
  end

  context "when hourly runs for the same card day overlap on separate connections", transaction: false do
    let(:next_run_ready) { Queue.new }

    before do
      first_run = Thread.current
      allow(DailyUsages::ContractLockService).to receive(:call!).and_wrap_original do |lock, **args, &block|
        next_run_ready << true unless Thread.current == first_run
        lock.call(**args, &block)
      end
    end

    it "does not record a second row after the first run commits" do
      contract_id = contract.id
      next_timestamp = timestamp + 1.hour
      next_run = nil

      ApplicationRecord.transaction do
        result
        next_run = Thread.new do
          ApplicationRecord.connection_pool.with_connection do
            described_class.call!(contract: Contract.find(contract_id), timestamp: next_timestamp)
          end
        ensure
          next_run_ready << true
        end
        # Keep the first row uncommitted until the second run reaches the write lock.
        Timeout.timeout(10) { next_run_ready.pop }
      end

      expect(Timeout.timeout(10) { next_run.value }.daily_usages).to eq([])
      expect(contract.daily_usages.where(contract_rate_card:, usage_date: Date.new(2027, 2, 10)).count).to eq(1)
    ensure
      next_run&.kill
    end
  end

  context "when the contract was terminated during the usage date" do
    before { contract.update!(status: :terminated, terminated_at: Time.zone.parse("2027-02-10 18:00:00")) }

    it "records its last day" do
      expect { result }.to change(DailyUsage, :count).by(1)
      expect(result.daily_usages.sole.usage_date).to eq(Date.new(2027, 2, 10))
    end
  end

  context "when the contract was terminated after a previous day of its window was recorded" do
    let(:event_timestamps) { [Time.zone.parse("2027-02-05 10:00:00")] }

    before do
      described_class.call!(contract:, timestamp: Time.zone.parse("2027-02-06 00:05:00"))
      create_event(Time.zone.parse("2027-02-10 10:00:00"))
      contract.update!(status: :terminated, terminated_at: Time.zone.parse("2027-02-10 18:00:00"))
    end

    it "records the difference with that day, although the window now ends earlier" do
      daily_usage = result.daily_usages.sole.reload

      expect(daily_usage.to_datetime).to be < BillingSegment.inclusive_end(Time.zone.parse("2027-03-01"))
      expect(daily_usage.usage["amount_cents"]).to eq(400)
      expect(daily_usage.usage_diff["amount_cents"]).to eq(200) # 400 - 200 on Feb 5
    end
  end

  context "when the contract was ended by date on the previous day" do
    # Terminated at the local midnight that follows its last day, Feb 9.
    before { contract.update!(status: :terminated, terminated_at: Time.zone.parse("2027-02-10 00:00:00")) }

    it "records nothing for the day after its end" do
      expect { result }.not_to change(DailyUsage, :count)
    end
  end

  context "when the contract was terminated before the usage date" do
    before { contract.update!(status: :terminated, terminated_at: Time.zone.parse("2027-02-09 18:00:00")) }

    it "records nothing" do
      expect { result }.not_to change(DailyUsage, :count)
    end
  end

  context "when the card has no usage" do
    let(:event_timestamps) { [] }

    it "records nothing" do
      expect { result }.not_to change(DailyUsage, :count)
    end
  end

  context "when the card has no usage on later runs of the scheduling window", cache: :memory, transaction: false do
    let(:event_timestamps) { [] }
    let(:cache_key) { "daily_usages/contract_rate_card/#{contract_rate_card.id}/2027-02-10" }

    it "computes the usage once" do
      allow(Contracts::CurrentUsageService).to receive(:call).and_call_original

      ApplicationRecord.transaction do
        result
        expect(Rails.cache.exist?(cache_key)).to be(false)
      end
      described_class.call!(contract:, timestamp: timestamp + 1.hour)

      expect(Rails.cache.exist?(cache_key)).to be(true)
      expect(Contracts::CurrentUsageService).to have_received(:call).once
    end

    it "does not mark the day as computed if the outer transaction rolls back" do
      ApplicationRecord.transaction do
        result
        raise ActiveRecord::Rollback
      end

      expect(Rails.cache.exist?(cache_key)).to be(false)
    end
  end

  context "with a fixed card" do
    let(:fixed_rate_card) { create(:rate_card, organization:, product: create(:product, :fixed, organization:)) }

    before do
      create(:contract_rate_card, organization:, contract:, rate_card: fixed_rate_card,
        effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
      create(:rate_card_rate, organization:, rate_card: fixed_rate_card, effective_from: Time.zone.parse("2027-01-01"))
    end

    it "records the metered card only" do
      expect(result.daily_usages.map(&:contract_rate_card)).to eq([contract_rate_card])
    end
  end

  context "when it is the card's billing day" do
    let(:timestamp) { Time.zone.parse("2027-03-01 00:05:00") }
    let(:event_timestamps) { [Time.zone.parse("2027-02-05 10:00:00")] }

    before do
      described_class.call!(contract:, timestamp: Time.zone.parse("2027-02-06 00:05:00"))
      create_event(Time.zone.parse("2027-02-28 10:00:00"))
      create_event(Time.zone.parse("2027-03-01 00:01:00"))
    end

    it "records the last day of the window that just closed" do
      daily_usage = result.daily_usages.sole.reload

      expect(daily_usage).to have_attributes(
        usage_date: Date.new(2027, 2, 28),
        from_datetime: Time.zone.parse("2027-02-01"),
        to_datetime: BillingSegment.inclusive_end(Time.zone.parse("2027-03-01"))
      )
      expect(daily_usage.usage["amount_cents"]).to eq(400) # Feb 5 and Feb 28 events, not the March one
      expect(daily_usage.usage_diff["amount_cents"]).to eq(200) # 400 - 200 on Feb 5
    end
  end

  context "when it is the day after the card's billing day" do
    let(:timestamp) { Time.zone.parse("2027-03-02 00:05:00") }
    let(:event_timestamps) { [Time.zone.parse("2027-02-28 10:00:00"), Time.zone.parse("2027-03-01 10:00:00")] }

    before do
      described_class.call!(contract:, timestamp: Time.zone.parse("2027-03-01 00:05:00"))
    end

    it "restarts the new window from its full usage" do
      daily_usage = result.daily_usages.sole.reload

      expect(daily_usage).to have_attributes(
        usage_date: Date.new(2027, 3, 1),
        from_datetime: Time.zone.parse("2027-03-01"),
        to_datetime: BillingSegment.inclusive_end(Time.zone.parse("2027-04-01"))
      )
      expect(daily_usage.usage["amount_cents"]).to eq(200) # the Mar 1 event only
      expect(daily_usage.usage_diff).to eq(daily_usage.usage)
    end
  end

  context "with a customer timezone ahead of UTC" do
    let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo", currency: "EUR") }
    # Feb 11, 00:05 in Tokyo.
    let(:timestamp) { Time.zone.parse("2027-02-10 15:05:00") }

    it "records the previous day of the customer" do
      expect(result.daily_usages.sole.usage_date).to eq(Date.new(2027, 2, 10))
    end
  end

  context "when a rate takes effect inside the usage date" do
    let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo", currency: "EUR") }
    # Feb 11, 00:05 in Tokyo. The new arrears rate starts at UTC midnight, 09:00 in Tokyo on Feb 10.
    let(:timestamp) { Time.zone.parse("2027-02-10 15:05:00") }
    let(:boundary) { Time.zone.parse("2027-02-10 00:00:00") }
    let(:event_timestamps) { [Time.zone.parse("2027-02-05 01:00:00")] }

    before do
      described_class.call!(contract:, timestamp: Time.zone.parse("2027-02-05 15:05:00"))
      create(:rate_card_rate, organization:, rate_card:, effective_from: boundary, rate_properties: {"amount" => "3"})
      create_event(Time.zone.parse("2027-02-09 20:00:00")) # Feb 10, 05:00 in Tokyo, before the new rate
      create_event(Time.zone.parse("2027-02-10 03:00:00")) # Feb 10, 12:00 in Tokyo, after it
    end

    it "records the cycle in one row, with the usage of both rates" do
      daily_usage = result.daily_usages.sole.reload

      expect(daily_usage).to have_attributes(
        usage_date: Date.new(2027, 2, 10),
        from_datetime: Time.zone.parse("2027-01-31 15:00:00"), # Feb 1 in Tokyo
        to_datetime: BillingSegment.inclusive_end(Time.zone.parse("2027-02-28 15:00:00"))
      )
      # The Feb 5 and Feb 10 05:00 events at 2 EUR, and the Feb 10 12:00 event at 3 EUR.
      expect(daily_usage.usage["amount_cents"]).to eq(700)
      expect(daily_usage.usage_diff["amount_cents"]).to eq(500) # 700 - 200 on Feb 5
    end

    context "with segment billing" do
      let(:billing_scope) { "segment" }

      it "records the segment that ended during the day and the one that started" do
        daily_usages = result.daily_usages.map(&:reload).sort_by(&:from_datetime)

        expect(daily_usages.map(&:usage_date)).to eq([Date.new(2027, 2, 10)] * 2)

        ended, started = daily_usages
        expect(ended.to_datetime).to eq(BillingSegment.inclusive_end(boundary))
        expect(ended.usage["amount_cents"]).to eq(400) # the Feb 5 and Feb 10 05:00 events at 2 EUR
        expect(ended.usage_diff["amount_cents"]).to eq(200) # 400 - 200 on Feb 5

        expect(started.from_datetime).to eq(boundary)
        expect(started.usage["amount_cents"]).to eq(300) # the Feb 10 12:00 event at 3 EUR
        expect(started.usage_diff).to eq(started.usage)
      end
    end
  end

  context "with a deferred Max run and an eventless closing segment", :premium do
    let(:billable_metric) { create(:max_billable_metric, organization:, field_name: "value") }
    let(:event_timestamps) { [] }
    let(:opening_rate_model) { "percentage" }
    let(:opening_rate_properties) { {"rate" => "10", "per_transaction_min_amount" => "1"} }
    let(:opening_events) { [Time.zone.parse("2027-02-05")] }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-10"), rate_properties: {"amount" => "3"})
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-15"),
        rate_model: "package", rate_properties: {"amount" => "3", "package_size" => 5, "free_units" => 0})
      opening_events.each { |at| create_event(at, properties: {value: 0}) }
    end

    it "keeps the reached zero boundary but excludes the future rate from daily usage" do
      charge_usage = result.daily_usages.sole.usage.fetch("charges_usage").sole

      expect(charge_usage.fetch("rate_card").fetch("rate_model")).to eq("standard")
      expect(charge_usage.slice("units", "events_count", "total_aggregated_units", "amount_cents"))
        .to eq("units" => "0.0", "events_count" => 1, "total_aggregated_units" => "0.0", "amount_cents" => 100)
    end

    context "without observations anywhere in the cycle" do
      let(:opening_events) { [] }

      it "creates no daily row for empty segments" do
        expect(result.daily_usages).to be_empty
      end
    end
  end

  context "when an eventless weighted slice rounds to zero" do
    let(:billable_metric) do
      create(:billable_metric, organization:, aggregation_type: :weighted_sum_agg, recurring: true, field_name: "quantity",
        weighted_interval: :seconds, rounding_function: "floor", rounding_precision: 0)
    end
    let(:event_timestamps) { [] }

    before do
      create_event(Time.zone.parse("2027-02-05"), properties: {quantity: 1})
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-10"),
        rate_properties: {"amount" => "3"})
    end

    it "retains its closing active units even though its weighted units and local count are zero" do
      charge_usage = result.daily_usages.sole.usage.fetch("charges_usage").sole

      expect(charge_usage.slice("units", "events_count", "total_aggregated_units", "amount_cents"))
        .to eq("units" => "0.0", "events_count" => 1, "total_aggregated_units" => "1.0", "amount_cents" => 0)
    end
  end

  context "when the rate changes twice inside the usage date" do
    let(:rate_card) { create(:rate_card, organization:, product:, product_filter:, currency: "EUR", billing_timing: "advance") }
    let(:event_timestamps) { [Time.zone.parse("2027-02-10 04:00:00")] }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-10 06:00:00"), rate_properties: {"amount" => "3"})
      create(:rate_card_rate, organization:, rate_card:, effective_from: Time.zone.parse("2027-02-10 12:00:00"), rate_properties: {"amount" => "5"})
      create_event(Time.zone.parse("2027-02-10 08:00:00"))
      create_event(Time.zone.parse("2027-02-10 14:00:00"))
    end

    it "records the cycle in one row, named by the latest rate that priced it" do
      daily_usage = result.daily_usages.sole.reload

      expect(daily_usage.from_datetime).to eq(Time.zone.parse("2027-02-01"))
      expect(daily_usage.usage["amount_cents"]).to eq(1000) # one event at 2 EUR, one at 3 EUR and one at 5 EUR
    end

    context "with segment billing" do
      let(:billing_scope) { "segment" }

      it "records each of the three segments of the day" do
        daily_usages = result.daily_usages.map(&:reload).sort_by(&:from_datetime)

        expect(daily_usages.map { |du| du.usage["amount_cents"] }).to eq([200, 300, 500])
        expect(daily_usages.drop(1).map(&:from_datetime)).to eq([Time.zone.parse("2027-02-10 06:00:00"), Time.zone.parse("2027-02-10 12:00:00")])
      end

      context "with another card sharing the day's cutoff and first rate boundary" do
        let(:first_boundary) { Time.utc(2027, 2, 10, 6) }
        let(:second_boundary) { Time.utc(2027, 2, 10, 12) }
        let(:london_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
        let(:london_rate_card) do
          create(:rate_card, :advance, organization:, product: create(:product, :metered, organization:, billable_metric: london_metric))
        end
        let(:london_card) do
          create(:contract_rate_card, organization:, contract:, rate_card: london_rate_card, billing_scope:, billing_timezone: "Europe/London",
            effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
        end

        before do
          london_card
          create(:rate_card_rate, organization:, rate_card: london_rate_card, effective_from: Time.utc(2027, 1, 1), rate_properties: {"amount" => "2"})
          create(:rate_card_rate, organization:, rate_card: london_rate_card, effective_from: first_boundary, rate_properties: {"amount" => "3"})
          [first_boundary - 1.hour, first_boundary + 1.hour].each do |event_timestamp|
            create(:event, organization:, customer:, external_subscription_id: contract.external_id,
              code: london_metric.code, timestamp: event_timestamp)
          end
          allow(Contracts::CurrentUsageService).to receive(:call).and_call_original
          allow(Fees::ChargeService).to receive(:call!).and_call_original
        end

        it "prices each cutoff once and records each card's windows newest first" do
          rows = result.daily_usages.map { |row| [row.contract_rate_card_id, row.reload.usage.fetch("amount_cents")] }
          expected_amounts = {contract_rate_card.id => [500, 300, 200], london_card.id => [300, 200]} # One event at each rate.
          expect(rows).to eq(expected_amounts.sort.flat_map { |id, amounts| amounts.map { [id, it] } })

          [Time.utc(2027, 2, 10).end_of_day, BillingSegment.inclusive_end(second_boundary),
            BillingSegment.inclusive_end(first_boundary)].each do |cutoff|
            expect(Contracts::CurrentUsageService).to have_received(:call).with(hash_including(timestamp: cutoff)).once
          end
          expect(Contracts::CurrentUsageService).to have_received(:call).exactly(3).times
          expect(Fees::ChargeService).to have_received(:call!).exactly(5).times # Two cards at two cutoffs, only the UTC card at the other.
        end
      end
    end
  end

  context "with cards on different billing timezones" do
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, billing_timezone: "UTC",
        effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
    end
    let(:tokyo_metric) { create(:billable_metric, organization:, aggregation_type: :count_agg) }
    let(:tokyo_rate_card) do
      create(:rate_card, organization:, product: create(:product, :metered, organization:, billable_metric: tokyo_metric), currency: "EUR")
    end
    let(:tokyo_card) do
      create(:contract_rate_card, organization:, contract:, rate_card: tokyo_rate_card, billing_timezone: "Asia/Tokyo",
        effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
    end
    let(:tokyo_event_timestamps) { [Time.utc(2027, 2, 5, 10)] }
    # Feb 11, 00:05 in Tokyo, still Feb 10 in UTC.
    let(:timestamp) { Time.zone.parse("2027-02-10 15:05:00") }

    before do
      create(:rate_card_rate, organization:, rate_card: tokyo_rate_card, effective_from: Time.zone.parse("2027-01-01"),
        rate_properties: {"amount" => "2"})
      tokyo_event_timestamps.each do |event_timestamp|
        create(:event, organization:, customer:, external_subscription_id: contract.external_id,
          code: tokyo_metric.code, timestamp: event_timestamp)
      end
      tokyo_card
    end

    it "records each card on the previous day of its own timezone" do
      expect(result.daily_usages.to_h { [it.contract_rate_card_id, it.usage_date] }).to eq(
        contract_rate_card.id => Date.new(2027, 2, 9),
        tokyo_card.id => Date.new(2027, 2, 10)
      )
    end

    context "when the contract terminated at UTC midnight during Tokyo's usage date" do
      let(:terminated_at) { Time.utc(2027, 2, 10) } # Feb 10, 09:00 in Tokyo.
      let(:timestamp) { Time.utc(2027, 2, 11, 0, 5) }
      let(:tokyo_event_timestamps) { [terminated_at - 1.hour, terminated_at + 1.hour] }

      before { contract.update!(status: :terminated, terminated_at:) }

      it "records only the Tokyo card's last day, with usage before termination" do
        expect { result }.to change(DailyUsage, :count).by(1)

        daily_usage = result.daily_usages.sole.reload
        expect(daily_usage).to have_attributes(
          contract_rate_card_id: tokyo_card.id,
          usage_date: Date.new(2027, 2, 10),
          to_datetime: BillingSegment.inclusive_end(terminated_at)
        )
        expect(daily_usage.usage["amount_cents"]).to eq(200) # Only the pre-cutoff event at 2 EUR.
      end
    end

    context "when one card's day was already recorded" do
      # Feb 11, 00:05 in UTC: the UTC card enters Feb 10, which the Tokyo card recorded at its own midnight.
      let(:later_run) { described_class.call!(contract:, timestamp: Time.zone.parse("2027-02-11 00:05:00")) }

      before { described_class.call!(contract:, timestamp:) }

      it "records the other card's day" do
        expect { later_run }.to change(DailyUsage, :count).by(1)
        expect(later_run.daily_usages.map { [it.contract_rate_card_id, it.usage_date] })
          .to eq([[contract_rate_card.id, Date.new(2027, 2, 10)]])
      end
    end

    context "when a card has no usage", cache: :memory do
      let(:event_timestamps) { [] }

      it "marks only that card's day as computed" do
        result

        expect(Rails.cache.exist?("daily_usages/contract_rate_card/#{contract_rate_card.id}/2027-02-09")).to be(true)
        expect(Rails.cache.exist?("daily_usages/contract_rate_card/#{tokyo_card.id}/2027-02-10")).to be(false)
      end
    end
  end

  context "when the customer timezone changed after the card stored its own" do
    let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo", currency: "EUR") }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, billing_timezone: "UTC",
        effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
    end
    # Feb 11, 00:05 in Tokyo, still Feb 10 in UTC.
    let(:timestamp) { Time.zone.parse("2027-02-10 15:05:00") }

    it "records the previous day of the card's timezone" do
      expect(result.daily_usages.sole.usage_date).to eq(Date.new(2027, 2, 9))
    end

    context "when that day was already recorded" do
      before { described_class.call!(contract:, timestamp: Time.zone.parse("2027-02-10 00:05:00")) }

      it "records nothing more" do
        expect { result }.not_to change(DailyUsage, :count)
      end
    end
  end

  # A card created before it stored its timezone is read on its customer's day, as before.
  context "when the card has no stored billing timezone" do
    let(:customer) { create(:customer, organization:, timezone: "Asia/Tokyo", currency: "EUR") }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, billing_timezone: nil,
        effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
    end
    # Feb 11, 00:05 in Tokyo, still Feb 10 in UTC.
    let(:timestamp) { Time.zone.parse("2027-02-10 15:05:00") }

    it "records the previous day of the customer's timezone" do
      daily_usage = result.daily_usages.sole.reload

      expect(daily_usage).to have_attributes(
        contract_rate_card_id: contract_rate_card.id,
        usage_date: Date.new(2027, 2, 10),
        from_datetime: Time.zone.parse("2027-01-31 15:00:00"), # Feb 1 in Tokyo
        to_datetime: BillingSegment.inclusive_end(Time.zone.parse("2027-02-28 15:00:00")), # Mar 1 in Tokyo
        refreshed_at: timestamp
      )
      expect(daily_usage.usage).to include(
        "from_datetime" => "2027-02-01T00:00:00.000+09:00",
        "to_datetime" => "2027-02-28T23:59:59.999+09:00",
        "issuing_date" => "2027-03-01", # Feb 28 15:00 UTC on the Tokyo calendar
        "amount_cents" => 400 # 2 events at 2 EUR
      )
    end

    context "when that day was already recorded" do
      # Feb 11, 01:05 in Tokyo: the next run of the scheduling window.
      let(:next_run) { described_class.call!(contract:, timestamp: Time.zone.parse("2027-02-10 16:05:00")) }

      before { result }

      it "records nothing more" do
        expect { next_run }.not_to change(DailyUsage, :count)
      end
    end

    context "when the card has no usage", cache: :memory do
      let(:event_timestamps) { [] }

      it "marks the customer's day as computed" do
        result

        expect(Rails.cache.exist?("daily_usages/contract_rate_card/#{contract_rate_card.id}/2027-02-10")).to be(true)
        expect(Rails.cache.exist?("daily_usages/contract_rate_card/#{contract_rate_card.id}/2027-02-09")).to be(false)
      end
    end
  end

  context "when a rate takes effect inside the card's day on a timezone ahead of the customer's" do
    let(:billing_scope) { "segment" }
    let(:contract_rate_card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_scope:, billing_timezone: "Asia/Tokyo",
        effective_date: Date.new(2027, 1, 1), billing_anchor_date: Date.new(2027, 1, 1))
    end
    # Feb 11, 00:05 in Tokyo. The new rate starts at UTC midnight, 09:00 in Tokyo on Feb 10.
    let(:timestamp) { Time.zone.parse("2027-02-10 15:05:00") }
    let(:boundary) { Time.zone.parse("2027-02-10 00:00:00") }
    let(:event_timestamps) { [Time.zone.parse("2027-02-09 20:00:00"), Time.zone.parse("2027-02-10 03:00:00")] }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: boundary, rate_properties: {"amount" => "3"})
    end

    it "records the segment that ended during the card's day and the one that started" do
      ended, started = result.daily_usages.sort_by(&:from_datetime)

      expect(result.daily_usages.map(&:usage_date)).to eq([Date.new(2027, 2, 10)] * 2)
      expect(ended.to_datetime).to eq(BillingSegment.inclusive_end(boundary))
      expect(ended.usage["amount_cents"]).to eq(200) # the Feb 9 20:00 event at 2 EUR
      expect(started.from_datetime).to eq(boundary)
      expect(started.usage["amount_cents"]).to eq(300) # the Feb 10 03:00 event at 3 EUR
    end
  end

  context "when the previous release marked the contract's day as computed", cache: :memory do
    before { Rails.cache.write("daily_usages/contract/#{contract.id}/2027-02-10", true) }

    it "records the card's usage despite the old empty-day marker" do
      expect { result }.to change(DailyUsage, :count).by(1)
      expect(result.daily_usages.sole).to have_attributes(contract_rate_card:, usage_date: Date.new(2027, 2, 10))
    end
  end
end
