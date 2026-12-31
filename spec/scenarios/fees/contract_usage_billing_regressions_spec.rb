# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Contract usage billing behavior" do
  # Bills as the hourly clock does: due operations are persisted first, then processed.
  def bill_due_operations(timestamp)
    BillingOperations::ScheduleService.call!(customer:, timestamp:)
    BillingOperations::ProcessService.call!(customer:, timestamp:)
  end

  let(:organization) { create(:organization, feature_flags: ["product_catalog"], webhook_url: nil) }
  let(:customer) { create(:customer, organization:, currency: "USD", timezone: "UTC") }
  let(:started_at) { Time.zone.parse("2026-10-06 00:00:00") }
  let(:boundary) { started_at + 1.month }
  let(:contract) do
    create(:contract, organization:, customer:, started_at:,
      billing_entity: customer.billing_entity)
  end
  let(:aggregation_type) { :sum_agg }
  let(:recurring) { true }
  let(:field_name) { "units" }
  let(:billable_metric) do
    create(:billable_metric, organization:, aggregation_type:, recurring:, field_name:,
      weighted_interval: (aggregation_type == :weighted_sum_agg) ? :seconds : nil)
  end
  let(:product) { create(:product, organization:, billable_metric:) }
  let(:timing) { :advance }
  let(:proration) { false }
  let(:display) { true }
  let(:regroup) { nil }
  let(:product_filter) { nil }
  let(:rate_card) do
    create(:rate_card, organization:, product:, product_filter:, currency: "USD", billing_timing: timing,
      proration:, display_on_invoice: display, regroup_paid_fees: regroup)
  end
  let(:rate_model) { :standard }
  let(:rate_properties) { {"amount" => "1"} }
  let(:billing_interval_unit) { :month }
  let(:rate) do
    RateCardRates::CreateService.call!(rate_card:, params: {
      code: "qa-rate", effective_from: started_at, rate_model:, rate_properties:,
      billing_interval_unit:, billing_interval_count: 1
    }).rate_card_rate
  end
  let(:card) do
    create(:contract_rate_card, organization:, contract:, rate_card:,
      effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
  end

  around do |example|
    travel_to(started_at + 12.hours) { example.run }
  end

  before do
    rate
    card
    contract.applied_rate_cards.find_each do |contract_rate_card|
      ContractRateCards::ResetBillingClockService.call!(contract_rate_card:)
    end
  end

  describe "advance event invoices" do
    subject(:event_fees) do
      inputs.each_with_index do |input, index|
        event_at = input.fetch(:at, started_at + (index + 1).hours)
        travel_to(input.fetch(:received_at, event_at))
        create_event({external_contract_id: contract.external_id, code: billable_metric.code,
          timestamp: event_at.to_i, properties: input.fetch(:properties, {}).merge(field_name => input.fetch(:value))}, perform_jobs: false)
        perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob])
      end
      Fee.where(contract:, fee_type: :product).order(:created_at).to_a
    end

    let(:inputs) { [3, 7, -3, 4].map { |value| {value: value.to_s} } }
    let(:invoices) { event_fees.map(&:invoice).uniq }

    context "when an advance event was queued before cycle coverage windows were serialized" do
      let(:pricing_job) { Invoices::CreatePayInAdvanceChargeJob }
      let(:fee) { Fee.where(contract:, fee_type: :product).sole }
      let(:segment_start) { started_at + 4.days }
      let(:event_at) { segment_start + 1.hour }
      let(:second_rate) do
        create(:rate_card_rate, organization:, rate_card:, effective_from: segment_start, rate_properties: {"amount" => "2"})
      end

      before do
        second_rate
        travel_to(event_at)
        create_event({external_contract_id: contract.external_id, code: billable_metric.code,
          timestamp: event_at.to_i, properties: {field_name => "3"}}, perform_jobs: false)
        perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob, pricing_job])
        job = enqueued_jobs(only: [pricing_job]).sole
        job.fetch("arguments").sole.fetch("metered_item").delete("cycle_coverage_window")
        perform_all_enqueued_jobs(only: [pricing_job])
      end

      shared_examples "prices the queued segment" do
        it "charges three units at the second rate and keeps the segment's coverage" do
          expect(fee).to have_attributes(rate_card_rate: second_rate, units: 3, amount_cents: 600)
          expect(fee.properties).to include("from_datetime" => segment_start.iso8601(6),
            "to_datetime" => BillingSegment.inclusive_end(boundary).iso8601(6))
          if display
            expect(fee.invoice).to be_finalized
            expect(fee.invoice.fees_amount_cents).to eq(600)
          else
            expect(fee.invoice).to be_nil
          end
        end
      end

      include_examples "prices the queued segment"

      context "when the card creates a standalone fee" do
        let(:display) { false }
        let(:pricing_job) { Fees::CreatePayInAdvanceJob }

        include_examples "prices the queued segment"
      end
    end

    context "when the rebound stays below the billed maximum" do
      let(:inputs) { [3, 7, -3, 2, 2].map { |value| {value: value.to_s} } }

      it "charges nothing until usage exceeds ten" do
        expect(event_fees.map(&:amount_cents)).to eq([300, 700, 0, 0, 100])
      end
    end

    context "when checking usage after a decrease" do
      let(:inputs) { [3, 7, -3].map { |value| {value: value.to_s} } }

      it "reports current usage separately from the billed maximum" do
        event_fees
        event = Event.where(organization:, external_subscription_id: contract.external_id).order(:timestamp).last
        selection = Events::PayInAdvanceMeteredItemsResolver.call!(event:).selections.sole
        item = selection.metered_item
        usage = BillableMetrics::AggregationFactory.new_instance(
          metered_item: item, billing_context: selection.billing_context,
          boundaries: item.aggregation_boundaries, current_usage: true
        ).aggregate(options: {is_current_usage: true, is_pay_in_advance: true})

        expect(usage).to have_attributes(current_usage_units: 7, aggregation: 10)
      end
    end

    context "when the first event of a renewed period is negative" do
      let(:rate_properties) { {"amount" => "10"} }
      let(:inputs) do
        values.each_with_index.map { |value, index| {at: boundary + (index + 1).hours, value: value.to_s} }
      end
      let(:values) { [-5, 5, 3] }
      let(:second_period_fees) { event_fees.select { |fee| fee.pay_in_advance_event_id && fee.created_at >= boundary } }

      before do
        travel_to(started_at + 1.hour)
        create_event({external_contract_id: contract.external_id, code: billable_metric.code,
          timestamp: Time.current.to_i, properties: {field_name => "10"}}, perform_jobs: false)
        perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob])

        travel_to(boundary)
        bill_due_operations(boundary)
      end

      it "bills only the units above the ten billed at renewal" do
        # -5 and +5 stay at or below the 10 units billed at renewal; +3 reaches 13 = 3 units x 10 USD.
        expect(second_period_fees.map(&:amount_cents)).to eq([0, 0, 3000])
      end

      context "when the rebound stays below the renewal units" do
        let(:values) { [-5, 3] }

        it "bills nothing" do
          # 10 - 5 + 3 = 8 units, below the 10 billed at renewal.
          expect(second_period_fees.map(&:amount_cents)).to eq([0, 0])
        end
      end

      context "when checking usage after the rebound" do
        let(:values) { [-5, 5] }

        it "shows the renewal units in the current usage" do
          event_fees
          usage = api_call(perform_jobs: false) do
            get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/current_usage")
          end

          # 10 - 5 + 5 = 10 units, the 10 billed at renewal: 10 x 10 USD.
          expect(usage[:current_usage][:rate_cards].sole).to include(units: "10.0", amount_cents: 10_000)
        end
      end

      context "with a percentage rate that has a fixed amount" do
        let(:rate_model) { :percentage }
        let(:rate_properties) { {"rate" => "10", "fixed_amount" => "2"} }
        let(:values) { [-5, 5] }

        it "charges no per-event fixed fee for the rebound below the maximum" do
          # The +5 brings the total back to 10, below the renewal maximum: no units and no fixed fee.
          expect(second_period_fees.last.amount_cents).to eq(0)
        end
      end
    end

    context "when usage is grouped" do
      let(:rate_properties) { {"amount" => "1", "pricing_group_keys" => ["region"]} }
      let(:inputs) do
        [[3, "eu"], [7, "eu"], [-3, "eu"], [4, "us"], [4, "eu"]].map do |value, region|
          {value: value.to_s, properties: {"region" => region}}
        end
      end

      it "keeps the current usage and maximum separate for each group" do
        expect(event_fees.map(&:amount_cents)).to eq([300, 700, 0, 400, 100])
      end
    end

    context "when another contract card prices the same metric" do
      let(:other_product) { create(:product, organization:, billable_metric:) }
      let(:other_rate_card) { create(:rate_card, organization:, product: other_product, currency: "USD", billing_timing: timing) }
      let(:other_rate) do
        RateCardRates::CreateService.call!(rate_card: other_rate_card, params: {
          code: "other-rate", effective_from: started_at, rate_model:, rate_properties:,
          billing_interval_unit: :month, billing_interval_count: 1
        }).rate_card_rate
      end
      let!(:other_card) do
        create(:contract_rate_card, organization:, contract:, rate_card: other_rate_card,
          effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
      end

      before { other_rate }

      it "bills each attachment independently" do
        fees_by_card = event_fees.group_by(&:contract_rate_card_id).transform_values { |fees| fees.map(&:amount_cents) }

        expect(fees_by_card).to eq(card.id => [300, 700, 0, 100], other_card.id => [300, 700, 0, 100])
      end
    end

    context "when two events of the card are priced at the same time", transaction: false do
      subject(:event_fees) do
        %w[user_1 user_2].each do |user_id|
          create_event({external_contract_id: contract.external_id, code: billable_metric.code,
            timestamp: (started_at + 1.hour).to_i, properties: {field_name => user_id}}, perform_jobs: false)
        end
        perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob, pricing_job])

        pricing_jobs = enqueued_jobs(only: [pricing_job])
        queue_adapter.enqueued_jobs -= pricing_jobs
        pricing_jobs.map { |job|
          Thread.new { ApplicationRecord.connection_pool.with_connection { ActiveJob::Base.deserialize(job).perform_now } }
        }.each(&:join)

        Fee.where(contract:, fee_type: :product).order(:created_at).to_a
      end

      let(:aggregation_type) { :unique_count_agg }
      let(:field_name) { "user_id" }
      let(:pricing_job) { Invoices::CreatePayInAdvanceChargeJob }
      let(:current_usage) do
        api_call(perform_jobs: false) { get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/current_usage") }
      end

      before do
        both_priced = Concurrent::CountDownLatch.new(2)

        # Holds each event between pricing and saving, so both read the state before either writes it.
        allow(Charges::ApplyPayInAdvanceChargeModelService).to receive(:call).and_wrap_original do |method, **kwargs|
          method.call(**kwargs).tap do
            both_priced.count_down
            both_priced.wait(1)
          end
        end
      end

      # The threads leave their connections idle in the pools. A later example can be handed one of them,
      # outside its DatabaseCleaner transaction, and then commit its events into the next examples.
      after { [ApplicationRecord, EventsRecord].each { it.connection_pool.disconnect! } }

      it "counts both events in the persisted state and the current usage" do
        expect(event_fees.map(&:amount_cents)).to eq([100, 100])
        expect(CachedAggregation.where(contract:, product:).maximum(:current_aggregation)).to eq(2)
        expect(current_usage[:current_usage][:rate_cards].sole).to include(units: "2.0", amount_cents: 200)
      end

      context "when the card is not displayed on invoices" do
        let(:display) { false }
        let(:pricing_job) { Fees::CreatePayInAdvanceJob }

        it "counts both events in the persisted state and the current usage" do
          expect(event_fees.map(&:amount_cents)).to eq([100, 100])
          expect(CachedAggregation.where(contract:, product:).maximum(:current_aggregation)).to eq(2)
          expect(current_usage[:current_usage][:rate_cards].sole).to include(units: "2.0", amount_cents: 200)
        end
      end
    end

    context "with a product filter" do
      let(:product_filter) { create(:product_filter, organization:, product:) }
      let(:metric_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us]) }
      let(:inputs) do
        [[3, "eu"], [100, "us"], [7, "eu"], [-3, "eu"], [4, "eu"]].map do |value, region|
          {value: value.to_s, properties: {"region" => region}}
        end
      end

      before do
        create(:product_filter_value, organization:, product_filter:, billable_metric_filter: metric_filter, value: "eu")
      end

      it "keeps unmatched events out of both pricing and persisted state" do
        expect(event_fees.map(&:amount_cents)).to eq([300, 700, 0, 100])
        expect(CachedAggregation.where(contract:, product:).order(:created_at).pluck(:current_aggregation))
          .to eq([3, 10, 7, 11])
      end
    end

    context "with overlapping product filters on a non-recurring metric" do
      let(:recurring) { false }
      let(:product_filter) { create(:product_filter, organization:, product:, created_at: started_at) }
      let(:overlapping_filter) { create(:product_filter, organization:, product:, created_at: started_at + 1.second) }
      let(:metric_filter) { create(:billable_metric_filter, billable_metric:, key: "region", values: %w[25 50 75]) }
      let(:inputs) do
        [[3, "25"], [7, "50"], [5, "75"], [11, "other"]].map do |value, region|
          {value: value.to_s, properties: {"region" => region}}
        end
      end

      before do
        create(:product_filter_value, organization:, product_filter:, billable_metric_filter: metric_filter, value: "25")
        create(:product_filter_value, organization:, product_filter:, billable_metric_filter: metric_filter, value: "50")
        create(:product_filter_value, organization:, product_filter: overlapping_filter,
          billable_metric_filter: metric_filter, value: "50")
        create(:product_filter_value, organization:, product_filter: overlapping_filter,
          billable_metric_filter: metric_filter, value: "75")
      end

      it "aggregates only the selected filter's events and excludes unmatched usage" do
        expect(event_fees.map(&:amount_cents)).to eq([300, 700])
        expect(CachedAggregation.where(contract:, product:).order(:created_at).pluck(:current_aggregation)).to eq([3, 10])

        shared_event = Event.where(organization:, external_subscription_id: contract.external_id).order(:created_at).second
        selection = Events::PayInAdvanceMeteredItemsResolver.call!(event: shared_event).selections.sole
        usage = Fees::ChargeService.call!(
          invoice: nil,
          metered_item: selection.metered_item,
          billing_context: selection.billing_context,
          options: Fees::ChargeService::Options.new(context: :current_usage)
        )

        expect(usage.fees.sole.units).to eq(10)
      end

      context "when the contract does not price the older overlapping filter" do
        let(:overlapping_filter) { create(:product_filter, organization:, product:, created_at: started_at - 1.second) }

        it "bills the shared event on the priced filter" do
          expect(event_fees.map(&:amount_cents)).to eq([300, 700])
          expect(CachedAggregation.where(contract:, product:).order(:created_at).pluck(:current_aggregation)).to eq([3, 10])
        end
      end
    end

    it "bills only the unit above the previously billed maximum with standard pricing" do
      event_fees
      expect(CachedAggregation.where(contract:, product:).order(:created_at).pluck(:current_aggregation, :max_aggregation))
        .to eq([[3, 3], [10, 10], [7, 10], [11, 11]])
      expect(event_fees.map(&:amount_cents)).to eq([300, 700, 0, 100])
      expect(invoices.map(&:status)).to eq(["finalized"] * 4)
      expect(invoices.sum(&:total_amount_cents)).to eq(1100)
    end

    context "with graduated pricing" do
      let(:rate_model) { :graduated }
      let(:rate_properties) do
        {"graduated_ranges" => [
          {"to_value" => "10", "per_unit_amount" => "1", "flat_amount" => "0"},
          {"to_value" => nil, "per_unit_amount" => "0.5", "flat_amount" => "0"}
        ]}
      end

      it "bills only the unit above the first graduated tier" do
        expect(event_fees.map(&:amount_cents)).to eq([300, 700, 0, 50])
        expect(invoices.map(&:status)).to eq(["finalized"] * 4)
        expect(invoices.sum(&:total_amount_cents)).to eq(1050)
      end
    end

    context "with graduated percentage pricing" do
      let(:inputs) { [300, 700, -300, 400].map { |value| {value: value.to_s} } }
      let(:rate_model) { :graduated_percentage }
      let(:rate_properties) do
        {"graduated_percentage_ranges" => [
          {"to_value" => "1000", "rate" => "2", "flat_amount" => "0"},
          {"to_value" => nil, "rate" => "1", "flat_amount" => "5"}
        ]}
      end

      it "charges only the new tier exposure and its flat fee" do
        expect(event_fees.map(&:amount_cents)).to eq([600, 1400, 0, 600])
        expect(invoices.map(&:status)).to eq(["finalized"] * 4)
        expect(invoices.sum(&:total_amount_cents)).to eq(2600)
      end
    end

    context "with prorated standard pricing" do
      let(:proration) { true }
      let(:rate_properties) { {"amount" => "10"} }
      let(:inputs) do
        [[0, 3], [1, 7], [10, -3], [14, 4]].map do |days, value|
          {at: started_at + days.days + 1.hour, value: value.to_s}
        end
      end

      it "prorates only the newly reached unit for the remaining period" do
        expect(event_fees.map(&:amount_cents)).to eq([3000, 6774, 0, 548])
        expect(invoices.map(&:status)).to eq(["finalized"] * 4)
        expect(invoices.sum(&:total_amount_cents)).to eq(10_322)
      end
    end

    context "with recurring prorated unique-count pricing" do
      let(:started_at) { Time.zone.parse("2026-10-07 00:00:00") }
      let(:aggregation_type) { :unique_count_agg }
      let(:field_name) { "user_id" }
      let(:proration) { true }
      let(:rate_properties) { {"amount" => "10"} }
      let(:card) do
        create(:contract_rate_card, organization:, contract:, rate_card:,
          effective_date: started_at.to_date, billing_anchor_date: Date.new(2026, 10, 1))
      end
      let(:same_day_at) { Time.zone.parse("2026-10-07 08:38:41 UTC") }
      let(:inputs) do
        ["user-1", "user-2"].map do |user_id|
          {at: same_day_at, value: user_id, properties: {operation_type: "add"}}
        end
      end

      it "charges each distinct user the 25/31 opening-period amount" do
        expect(event_fees.map(&:amount_cents)).to eq([806, 806])
        expect(invoices.map(&:status)).to eq(["finalized", "finalized"])
        expect(invoices.map(&:total_amount_cents)).to eq([806, 806])
      end

      context "when the distinct users are added on separate days" do
        let(:inputs) do
          [
            {at: same_day_at, value: "user-1", properties: {operation_type: "add"}},
            {at: Time.zone.parse("2026-10-15 08:38:41 UTC"), value: "user-2", properties: {operation_type: "add"}}
          ]
        end

        it "charges the opening-period amount and then prorates the later user" do
          expect(event_fees.map(&:amount_cents)).to eq([806, 548])
          expect(invoices.map(&:status)).to eq(["finalized", "finalized"])
          expect(invoices.map(&:total_amount_cents)).to eq([806, 548])
        end
      end
    end

    context "with nonrecurring unique-count package pricing" do
      let(:aggregation_type) { :unique_count_agg }
      let(:recurring) { false }
      let(:field_name) { "user_id" }
      let(:rate_model) { :package }
      let(:rate_properties) { {"amount" => "5", "package_size" => 2, "free_units" => 0} }
      let(:inputs) { %w[A A B].map { |value| {value:} } }

      it "bills one package as distinct values accumulate" do
        expect(event_fees.map(&:amount_cents)).to eq([500, 0, 0])
      end

      context "with ClickHouse-backed event aggregation", clickhouse: true do
        subject(:event_fees) do
          Events::Stores::StoreFactory.with_override(store_class: Events::Stores::ClickhouseStore) do
            inputs.each_with_index do |input, index|
              travel_to(started_at + (index + 1).hours)
              attributes = {
                organization_id: organization.id, external_subscription_id: contract.external_id,
                code: billable_metric.code, transaction_id: "qa-#{index}", timestamp: Time.current,
                properties: {field_name => input.fetch(:value)}
              }
              Clickhouse::EventsEnriched.create!(**attributes, value: input.fetch(:value), enriched_at: Time.current)
              Events::PayInAdvanceService.call!(event: Events::Common.new(**attributes))
              perform_all_enqueued_jobs(except: [BillingOperations::ProcessJob])
            end
          end
          Fee.where(contract:, fee_type: :product).order(:created_at).to_a
        end

        let(:organization) do
          create(:organization, feature_flags: ["product_catalog"], webhook_url: nil, clickhouse_events_store: true)
        end

        it "bills one package when two distinct values arrive via ClickHouse" do
          expect(event_fees.map(&:amount_cents)).to eq([500, 0, 0])
        end
      end
    end
  end

  describe "recurring weighted SUM" do
    subject(:billing_result) do
      bill_due_operations(boundary)
    end

    let(:started_at) { Time.zone.parse("2026-10-02 00:00:00") }
    let(:timing) { :arrears }
    let(:aggregation_type) { :weighted_sum_agg }
    let(:field_name) { "gb" }
    let(:event) do
      create(:event, organization:, customer:, external_subscription_id: contract.external_id,
        code: billable_metric.code, timestamp: started_at, properties: {"gb" => "10"})
    end

    before { event }

    it "bills ten weighted units without a subscription context" do
      expect(billing_result.invoices.sole.fees.sole).to have_attributes(units: 10, amount_cents: 1000)
    end

    context "when manually billing the monthly contract" do
      subject(:manual_billing) do
        bill_due_operations(end_on)
      end

      let(:end_on) { Time.zone.parse("2026-11-02 00:00:00") }

      it "creates the finalized first-period invoice and fee" do
        invoice = manual_billing.invoices.sole

        expect(invoice).to have_attributes(status: "finalized", total_amount_cents: 1000)
        expect(invoice.fees.sole).to have_attributes(units: 10, amount_cents: 1000)
      end

      context "when billing through the second period" do
        let(:end_on) { Time.zone.parse("2026-12-02 00:00:00") }

        it "creates finalized invoices for both periods in separate processing runs" do
          first_run = manual_billing
          expect(first_run.invoices.map(&:total_amount_cents)).to eq([1000])
          expect(card.reload.next_billing_at).to be <= end_on

          second_run = bill_due_operations(end_on)
          invoices = first_run.invoices + second_run.invoices

          expect(invoices.map { |invoice| [invoice.status, invoice.total_amount_cents] })
            .to eq([["finalized", 1000]] * 2)
          expect(Invoice.where(customer:).order(:created_at).flat_map(&:fees).map { |fee| [fee.units, fee.amount_cents] })
            .to eq([[10, 1000]] * 2)
        end
      end
    end

    it "carries ten units into an eventless second period" do
      billing_result
      second_period = bill_due_operations(boundary + 1.month)

      expect(second_period.invoices.sole.fees.sole).to have_attributes(units: 10, amount_cents: 1000)
    end

    context "when an effective-date change replaces the contract rate card" do
      subject(:replacement_result) do
        Fees::ChargeService.call!(
          invoice:, metered_item: replacement_item, billing_context: Billing::Context.from(contract:),
          options: Fees::ChargeService::Options.new(context: :finalize)
        )
      end

      let(:event) { nil }
      let(:invoice) { create(:invoice, organization:, customer:, currency: "USD", status: :generating) }
      let(:replacement_rate_card) { create(:rate_card, organization:, product:, currency: "USD", billing_timing: timing) }
      let(:replacement_rate) do
        create(:rate_card_rate, organization:, rate_card: replacement_rate_card, rate_properties: {"amount" => "2"})
      end
      let(:replacement_card) do
        create(:contract_rate_card, organization:, contract:, rate_card: replacement_rate_card,
          effective_date: boundary.to_date, billing_anchor_date: started_at.to_date)
      end
      let(:replacement_segment) do
        create(:billing_segment, organization:, customer:, contract:, contract_rate_card: replacement_card,
          rate_card_rate: replacement_rate, rate_override: nil, currency: "USD", rate_properties: {"amount" => "2"},
          started_at: boundary, ended_at: BillingSegment.inclusive_end(boundary + 1.month),
          cycle_started_at: boundary, billing_at: boundary + 1.month)
      end
      let(:replacement_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: replacement_segment) }
      let(:closing_balance) do
        create(:cached_aggregation, organization:, charge: nil, contract: card.contract, product: card.product,
          external_subscription_id: contract.external_id, current_aggregation: 10,
          timestamp: BillingSegment.inclusive_end(boundary))
      end

      before { closing_balance }

      it "carries the cached units into the replacement price without replaying events" do
        expect(replacement_result.fees.sole).to have_attributes(
          contract_rate_card: replacement_card, units: 10, amount_cents: 2000
        )
        expect(replacement_result.cached_aggregations.sole).to have_attributes(contract:, product:, current_aggregation: 10)
      end

      context "with a balance for another contract" do
        let(:other_contract) { create(:contract, organization:, customer:) }
        let(:closing_balance) do
          create(:cached_aggregation, organization:, charge: nil, contract: other_contract, product:,
            external_subscription_id: contract.external_id, current_aggregation: 10,
            timestamp: BillingSegment.inclusive_end(boundary))
        end

        it "keeps the replacement contract's usage isolated" do
          expect(replacement_result.fees).to be_empty
        end
      end
    end

    context "when catching up through separate processing runs" do
      subject(:invoices) do
        Array.new(3) do
          bill_due_operations(boundary + 2.months).invoices
        end.flatten
      end

      it "carries the opening balance through each eventless period" do
        expect(invoices.flat_map(&:fees).map { |fee| [fee.units, fee.amount_cents] })
          .to eq([[10, 1000], [10, 1000], [10, 1000]])
      end

      context "with grouped usage" do
        let(:rate_properties) { {"amount" => "1", "pricing_group_keys" => ["region"]} }
        let(:event) do
          create(:event, organization:, customer:, external_subscription_id: contract.external_id,
            code: billable_metric.code, timestamp: started_at, properties: {"gb" => "10", "region" => "eu"})
        end

        it "uses only the latest closing balance for each group" do
          expect(invoices.flat_map(&:fees).map { |fee| [fee.units, fee.amount_cents, fee.grouped_by] })
            .to eq([[10, 1000, {"region" => "eu"}]] * 3)
        end
      end
    end

    context "when billing runs naturally on a three-day cadence" do
      subject(:natural_invoice) do
        Clock::ScheduleBillingOperationsJob.perform_now
        perform_all_enqueued_jobs(only: [BillingOperations::ScheduleJob, BillingOperations::ProcessJob])
        Invoice.where(customer:).sole
      end

      let(:boundary) { started_at + 3.days }
      let(:rate) do
        RateCardRates::CreateService.call!(rate_card:, params: {
          code: "qa-rate", effective_from: started_at, rate_model:, rate_properties:,
          billing_interval_unit: :day, billing_interval_count: 3
        }).rate_card_rate
      end

      before { travel_to(boundary + 14.hours + 58.minutes + 14.seconds) }

      it "creates a finalized first-period invoice visible after the cursor advances" do
        expect(natural_invoice).to have_attributes(status: "finalized", total_amount_cents: 1000)
        expect(natural_invoice.fees.sole).to have_attributes(units: 10, amount_cents: 1000)
        expect(contract.reload).to be_active
        expect(card.reload.next_billing_at).to eq(boundary + 3.days)

        get_with_token(organization, "/api/v2/invoices?external_customer_id=#{customer.external_id}")
        expect(response).to have_http_status(:success)
        expect(json[:invoices].map { |invoice| invoice[:lago_id] }).to eq([natural_invoice.id])

        get_with_token(organization, "/api/v2/fees?external_customer_id=#{customer.external_id}")
        expect(response).to have_http_status(:success)
        expect(json[:fees].map { |fee| fee[:lago_id] }).to eq([natural_invoice.fees.sole.id])
      end
    end
  end

  describe "paid fee reconciliation" do
    subject(:natural_invoices) do
      [boundary, observed_at].each do |timestamp|
        travel_to(timestamp)
        Clock::ScheduleBillingOperationsJob.perform_now
        perform_all_enqueued_jobs(only: billing_jobs)
      end
      Invoice.where(customer:).to_a
    end

    let(:recurring) { false }
    let(:display) { false }
    let(:regroup) { :invoice }
    let(:billing_interval_unit) { :day }
    let(:boundary) { started_at + 1.day }
    let(:observed_at) { boundary + 8.hours + 11.minutes }
    let(:billing_jobs) { [BillingOperations::ScheduleJob, BillingOperations::ProcessJob] }
    let(:fees) { Fee.where(contract:, fee_type: :product).order(:created_at).to_a }

    before do
      travel_to(started_at)
      perform_all_enqueued_jobs(only: billing_jobs)

      [3, 7, 1, 1, 1].each_with_index do |units, index|
        travel_to(started_at + (index + 1).hours)
        create_event({external_contract_id: contract.external_id, code: billable_metric.code,
          timestamp: Time.current.to_i, properties: {field_name => units}}, perform_jobs: false)
        perform_all_enqueued_jobs(except: billing_jobs)
      end

      fees.first(3).each { |fee| Fees::UpdateService.call!(fee:, params: {payment_status: "succeeded"}) }
    end

    it "creates standalone event fees before the natural close" do
      expect(fees.map(&:amount_cents)).to eq([300, 700, 100, 100, 100])
      expect(fees.map(&:payment_status)).to eq(%w[succeeded succeeded succeeded pending pending])
      expect(fees.map(&:invoice_id)).to eq([nil] * 5)
      expect(Invoice.where(customer:)).to be_empty
      expect(card.reload.next_billing_at).to eq(boundary)
    end

    it "regroups only paid fees at daily close and has one invoice at 08:11 UTC" do
      invoice = natural_invoices.sole

      expect(invoice).to have_attributes(
        total_amount_cents: 1100, payment_status: "succeeded", status: "finalized", created_at: boundary
      )
      expect(invoice.fees.pluck(:id)).to match_array(fees.first(3).map(&:id))
      expect(fees.map { |fee| fee.reload.invoice_id }).to eq([invoice.id, invoice.id, invoice.id, nil, nil])
      expect(fees.map(&:amount_cents)).to eq([300, 700, 100, 100, 100])
      expect(fees.map(&:payment_status)).to eq(%w[succeeded succeeded succeeded pending pending])
      expect(contract.reload).to be_active
      expect(card.reload.next_billing_at).to eq(boundary + 1.day)

      %w[v1 v2].each do |version|
        get_with_token(organization, "/api/#{version}/customers/#{customer.external_id}/invoices")
        expect(response).to have_http_status(:success)
        expect(json[:invoices].map { |item| item[:lago_id] }).to eq([invoice.id])
      end
    end

    context "without paid-fee regrouping" do
      let(:regroup) { nil }

      it "clears the billing date without invoicing any fees" do
        expect(natural_invoices).to eq([])
        expect(card.reload.next_billing_at).to be_nil
        expect(contract.reload).to be_active
        expect(fees.map { |fee| fee.reload.invoice_id }).to eq([nil] * 5)
        expect(fees.map(&:amount_cents)).to eq([300, 700, 100, 100, 100])
        expect(fees.map(&:payment_status)).to eq(%w[succeeded succeeded succeeded pending pending])

        %w[v1 v2].each do |version|
          get_with_token(organization, "/api/#{version}/customers/#{customer.external_id}/invoices")
          expect(response).to have_http_status(:success)
          expect(json[:invoices]).to eq([])
        end
      end
    end

    context "when manually billing a separate monthly fixture early" do
      subject(:manual_billing) do
        bill_due_operations(boundary)
      end

      let(:billing_interval_unit) { :month }
      let(:boundary) { started_at + 1.month }

      it "processes the future monthly cutoff and creates the paid invoice" do
        invoice = manual_billing.invoices.sole

        expect(Time.current.to_date).to eq(started_at.to_date)
        expect(invoice).to have_attributes(total_amount_cents: 1100, payment_status: "succeeded", status: "finalized")
        expect(invoice.fees.pluck(:id)).to match_array(fees.first(3).map(&:id))
        expect(fees.map { |fee| fee.reload.invoice_id }).to eq([invoice.id, invoice.id, invoice.id, nil, nil])
      end

      it "does not invoice the paid fees again on retry" do
        manual_billing

        expect do
          retry_result = bill_due_operations(boundary)
          expect(retry_result.invoices).to eq([])
        end.not_to change(Invoice, :count)
      end
    end
  end

  describe "prorated recurring close after a customer timezone change", :premium do
    subject(:close_invoice) do
      travel_to(boundary)
      Clock::ScheduleBillingOperationsJob.perform_now
      perform_all_enqueued_jobs(only: [BillingOperations::ScheduleJob])
      # The February close is planned, then the customer moves east before it is processed
      create_or_update_customer({external_id: customer.external_id, timezone: "Asia/Tokyo"}, perform_jobs: false)
      perform_all_enqueued_jobs(only: [BillingOperations::ProcessJob])
      Invoice.where(customer:).sole
    end

    let(:started_at) { Time.zone.parse("2026-02-01 00:00:00") }
    let(:timing) { :arrears }
    let(:proration) { true }
    let(:billing_timezone) { "UTC" }
    let(:card) do
      create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone:,
        effective_date: started_at.to_date, billing_anchor_date: started_at.to_date)
    end

    before do
      # Feb 10 10:00 UTC is Feb 10 19:00 in Tokyo
      travel_to(Time.zone.parse("2026-02-10 10:00:00"))
      create_event({external_contract_id: contract.external_id, code: billable_metric.code,
        timestamp: Time.current.to_i, properties: {field_name => "28"}})
    end

    it "prorates on the UTC days the card captured" do
      expect(close_invoice).to have_attributes(status: "finalized", total_amount_cents: 1900)
      # 28 units at 100 cents over the 19 UTC days Feb 10..Feb 28 of the 28-day February coverage
      expect(close_invoice.fees.sole).to have_attributes(units: 28, amount_cents: 28 * 100 * 19 / 28)
      expect(customer.reload.timezone).to eq("Asia/Tokyo")
    end

    it "previews the same proration through current usage after the timezone change" do
      travel_to(boundary - 1.second)
      create_or_update_customer({external_id: customer.external_id, timezone: "Asia/Tokyo"}, perform_jobs: false)
      usage = api_call(perform_jobs: false) do
        get_with_token(organization, "/api/v2/contracts/#{contract.external_id}/current_usage")
      end

      expect(usage[:current_usage][:rate_cards].sole).to include(
        units: "28.0", amount_cents: 28 * 100 * 19 / 28 # 19 UTC days with usage in the 28-day period
      )
    end

    context "with a legacy card without a billing timezone" do
      let(:billing_timezone) { nil }

      it "prorates on the customer's current days" do
        # 28 units at 100 cents over the 20 Tokyo days Feb 10..Mar 1 (the coverage ends Mar 1 09:00 in Tokyo) of 28
        expect(close_invoice.fees.sole).to have_attributes(units: 28, amount_cents: 28 * 100 * 20 / 28)
      end
    end
  end
end
