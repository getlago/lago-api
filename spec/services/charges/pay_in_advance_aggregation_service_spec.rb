# frozen_string_literal: true

require "rails_helper"

RSpec.describe Charges::PayInAdvanceAggregationService do
  subject(:agg_service) do
    described_class.new(metered_item:, billing_context:)
  end

  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:aggregation_type) { "count_agg" }
  let_it_be(:billable_metric, refind: true) { create(:billable_metric, organization:, aggregation_type:, field_name: "item_id") }

  before_all do
    create_default(:plan)
  end

  let(:charge) { create(:standard_charge, billable_metric:, pay_in_advance: true) }
  let(:billing_context) { Billing::Context.from(subscription:) }
  let(:boundaries) do
    BillingPeriodBoundaries.new(
      from_datetime: subscription.started_at.beginning_of_day,
      to_datetime: subscription.started_at.end_of_month.end_of_day,
      charges_from_datetime: subscription.started_at.beginning_of_day,
      charges_to_datetime: subscription.started_at.end_of_month.end_of_day,
      charges_duration: subscription.started_at.end_of_month.end_of_day - subscription.started_at.beginning_of_day,
      timestamp: subscription.started_at.end_of_month.to_i
    )
  end
  let(:agg_result) { BillableMetrics::Aggregations::BaseService::Result.new }
  let(:subscription_context) { an_instance_of(Billing::Context) }
  let(:metered_item) do
    Fees::ChargeService::MeteredItem.from_charge(
      charge:, boundaries:, charge_filter:, properties:, event: common_event
    )
  end
  let(:aggregation_boundaries) do
    {
      from_datetime: metered_item.boundaries.charges_from_datetime,
      to_datetime: metered_item.boundaries.charges_to_datetime,
      charges_duration: metered_item.boundaries.charges_duration,
      max_timestamp: metered_item.event.timestamp
    }
  end
  let(:charge_filter) { nil }
  let(:event) { create(:event, organization:, external_subscription_id: subscription.external_id, timestamp: subscription.started_at + 3.days + 1.hour) }
  let(:common_event) { Events::CommonFactory.new_instance(source: event) }
  let(:properties) { {} }

  let_it_be(:customer, refind: true) { create(:customer, organization:) }
  let_it_be(:subscription, refind: true) do
    create(:subscription, customer:, started_at: DateTime.parse("2023-03-15"))
  end

  describe "#call" do
    context "with custom aggregation and an unsaved default filter" do
      let(:billable_metric) { create(:custom_billable_metric, organization:) }
      let(:charge_filter) { ChargeFilter.new(charge:) }
      let(:properties) { charge.properties }
      let(:charge) do
        create(:standard_charge, billable_metric:, pay_in_advance: true,
          properties: {"amount" => "100", "custom_properties" => {"multiplier" => "2"}})
      end
      let(:custom_service) { instance_double(BillableMetrics::Aggregations::CustomService, aggregate: agg_result) }

      it "passes the resolved charge properties to the custom aggregation service" do
        create(:charge_filter, charge:)
        allow(BillableMetrics::Aggregations::CustomService).to receive(:new).and_return(custom_service)

        result = agg_service.call

        expect(result.pay_in_advance_count_delta).to eq(1)

        expect(BillableMetrics::Aggregations::CustomService).to have_received(:new).with(
          event_store: instance_of(Events::Stores::PostgresStore),
          metered_item:,
          billing_context: subscription_context,
          boundaries: aggregation_boundaries,
          initial_value: nil,
          initial_period: nil,
          filters: anything
        )
      end
    end

    context "when the metered item is backed by a billing segment" do
      let(:contract) { create(:contract, organization:, customer:) }
      let(:product) { create(:product, :metered, organization:, billable_metric:) }
      let(:rate_card) { create(:rate_card, :advance, organization:, product:) }
      let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:) }
      let(:billing_segment) do
        create(
          :billing_segment,
          organization:,
          customer:,
          contract:,
          contract_rate_card:,
          currency: "EUR",
          rate_properties: {"amount" => "10"}
        )
      end
      let(:event) do
        create(
          :event,
          organization:,
          external_subscription_id: contract.external_id,
          external_customer_id: customer.external_id,
          code: billable_metric.code
        )
      end
      let(:common_event) { Events::CommonFactory.new_instance(source: event) }
      let(:metered_item) { Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment:, event: common_event) }
      let(:billing_context) { Billing::Context.from(contract:) }
      let(:aggregator) { instance_double(BillableMetrics::Aggregations::BaseService, aggregate: agg_result) }

      before do
        allow(BillableMetrics::AggregationFactory).to receive(:new_instance).and_return(aggregator)
      end

      context "when the contract starts during the segment's first day" do
        let(:contract_started_at) { Time.current.beginning_of_day + 14.hours }
        let(:contract) { create(:contract, organization:, customer:, started_at: contract_started_at) }

        it "aggregates from the contract's start" do
          agg_service.call

          expect(BillableMetrics::AggregationFactory).to have_received(:new_instance)
            .with(hash_including(boundaries: hash_including(from_datetime: contract_started_at)))
        end
      end

      it "uses the contract billing context" do
        agg_service.call

        expect(BillableMetrics::AggregationFactory).to have_received(:new_instance).with(
          metered_item:,
          billing_context: have_attributes(contract:),
          boundaries: aggregation_boundaries,
          initial_value: nil,
          initial_period: nil,
          filters: anything
        )
      end

      context "with a recurring sum metric" do
        let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:, field_name: "value") }
        let(:started_at) { billing_segment.started_at }
        let(:snapshot_watermark) { started_at + 1.hour }
        let(:contract_rate_card) { create(:contract_rate_card, organization:, contract:, rate_card:, created_at: 1.month.ago) }
        let(:event) { create_contract_event(timestamp: started_at + 2.days, value: 5) }

        def create_contract_event(timestamp:, value:, created_at: timestamp)
          create(:event, organization:, external_subscription_id: contract.external_id, code: billable_metric.code,
            timestamp:, created_at:, properties: {value:})
        end

        before do
          allow(BillableMetrics::AggregationFactory).to receive(:new_instance).and_call_original
          organization.enable_feature_flag!(:persisted_recurring_values)

          create_contract_event(timestamp: started_at - 10.days, value: 10)
          # Dated in the snapshot period, ingested after its watermark
          create_contract_event(timestamp: started_at - 5.days, value: 7, created_at: snapshot_watermark + 1.minute)
        end

        it "reads the full history without a snapshot" do
          expect(agg_service.call.aggregation).to eq(10 + 7 + 5)
        end

        context "with a snapshot of the product written by an earlier arrears card" do
          before do
            create(:contract_recurring_aggregation_snapshot, organization:, contract:, product:, units: 100, events_count: 1,
              to_datetime: BillingSegment.inclusive_end(started_at), watermark: snapshot_watermark)
          end

          it "reads the full history, as the advance card reads no snapshot" do
            expect(agg_service.call.aggregation).to eq(10 + 7 + 5)
          end
        end
      end
    end

    describe "when count aggregation" do
      let(:count_service) { instance_double(BillableMetrics::Aggregations::CountService, aggregate: agg_result) }

      it "delegates to the count aggregation service" do
        allow(BillableMetrics::Aggregations::CountService).to receive(:new).and_return(count_service)

        result = agg_service.call

        expect(result.pay_in_advance_count_delta).to eq(1)

        expect(BillableMetrics::Aggregations::CountService).to have_received(:new)
          .with(
            event_store: an_instance_of(Events::Stores::PostgresStore),
            metered_item:,
            billing_context: subscription_context,
            boundaries: aggregation_boundaries,
            initial_value: nil,
            initial_period: nil,
            filters: {
              event: common_event,
              charge_id: charge.id
            }
          )

        expect(count_service).to have_received(:aggregate).with(
          options: {free_units_per_events: 0, free_units_per_total_aggregation: 0}
        )
      end

      # TODO(pricing_group_keys): remove after deprecation of grouped_by
      describe "when charge model has grouped_by property" do
        let(:charge) do
          create(
            :standard_charge,
            billable_metric:,
            pay_in_advance: true,
            properties: {"grouped_by" => ["operator"], "amount" => "100"}
          )
        end

        let(:event) do
          create(
            :event,
            organization:,
            external_subscription_id: subscription.external_id,
            properties: {"operator" => "foo"}
          )
        end

        it "delegates to the count aggregation service" do
          allow(BillableMetrics::Aggregations::CountService).to receive(:new).and_return(count_service)

          agg_service.call

          expect(BillableMetrics::Aggregations::CountService).to have_received(:new)
            .with(
              event_store: an_instance_of(Events::Stores::PostgresStore),
              metered_item:,
              billing_context: subscription_context,
              boundaries: aggregation_boundaries,
              initial_value: nil,
              initial_period: nil,
              filters: {
                event: common_event,
                charge_id: charge.id,
                grouped_by_values: {"operator" => "foo"}
              }
            )

          expect(count_service).to have_received(:aggregate).with(
            options: {free_units_per_events: 0, free_units_per_total_aggregation: 0}
          )
        end
      end

      describe "when charge model has pricing_group_keys property" do
        let(:charge) do
          create(
            :standard_charge,
            billable_metric:,
            pay_in_advance: true,
            properties: {"pricing_group_keys" => ["operator"], "amount" => "100"}
          )
        end

        let(:event) do
          create(
            :event,
            organization:,
            external_subscription_id: subscription.external_id,
            properties: {"operator" => "foo"}
          )
        end

        it "delegates to the count aggregation service" do
          allow(BillableMetrics::Aggregations::CountService).to receive(:new).and_return(count_service)

          agg_service.call

          expect(BillableMetrics::Aggregations::CountService).to have_received(:new)
            .with(
              event_store: an_instance_of(Events::Stores::PostgresStore),
              metered_item:,
              billing_context: subscription_context,
              boundaries: aggregation_boundaries,
              initial_value: nil,
              initial_period: nil,
              filters: {
                event: common_event,
                charge_id: charge.id,
                grouped_by_values: {"operator" => "foo"}
              }
            )

          expect(count_service).to have_received(:aggregate).with(
            options: {free_units_per_events: 0, free_units_per_total_aggregation: 0}
          )
        end

        context "with presentation_group_keys" do
          let(:charge) do
            create(
              :standard_charge,
              billable_metric:,
              pay_in_advance: true,
              properties: {
                "pricing_group_keys" => ["cloud"],
                "presentation_group_keys" => [{"value" => "region"}],
                "amount" => "100"
              }
            )
          end

          let(:event) do
            create(
              :event,
              organization:,
              external_subscription_id: subscription.external_id,
              properties: {"cloud" => "aws", "region" => "us-east-1"}
            )
          end

          it "includes both grouped_by_values and presentation_by in filters" do
            allow(BillableMetrics::Aggregations::CountService).to receive(:new).and_return(count_service)

            agg_service.call

            expect(BillableMetrics::Aggregations::CountService).to have_received(:new)
              .with(
                event_store: an_instance_of(Events::Stores::PostgresStore),
                metered_item:,
                billing_context: subscription_context,
                boundaries: aggregation_boundaries,
                initial_value: nil,
                initial_period: nil,
                filters: {
                  event: common_event,
                  charge_id: charge.id,
                  grouped_by_values: {"cloud" => "aws"},
                  presentation_by: ["region"]
                }
              )
          end
        end
      end

      describe "when charge model has presentation_group_keys property" do
        let(:charge) do
          create(
            :standard_charge,
            billable_metric:,
            pay_in_advance: true,
            properties: {"presentation_group_keys" => [{"value" => "region"}], "amount" => "100"}
          )
        end

        let(:event) do
          create(
            :event,
            organization:,
            external_subscription_id: subscription.external_id,
            properties: {"region" => "us-east-1"}
          )
        end

        it "includes presentation_by in filters" do
          allow(BillableMetrics::Aggregations::CountService).to receive(:new).and_return(count_service)

          agg_service.call

          expect(BillableMetrics::Aggregations::CountService).to have_received(:new)
            .with(
              event_store: an_instance_of(Events::Stores::PostgresStore),
              metered_item:,
              billing_context: subscription_context,
              boundaries: aggregation_boundaries,
              initial_value: nil,
              initial_period: nil,
              filters: {
                event: common_event,
                charge_id: charge.id,
                presentation_by: ["region"]
              }
            )
        end
      end

      describe "when charge accepts_target_wallet", :premium do
        let(:charge) do
          create(
            :standard_charge,
            billable_metric:,
            pay_in_advance: true,
            accepts_target_wallet: true
          )
        end

        let(:event) do
          create(
            :event,
            organization:,
            external_subscription_id: subscription.external_id,
            properties: {"target_wallet_code" => "my_wallet"}
          )
        end

        before do
          organization.update!(premium_integrations: ["events_targeting_wallets"])
        end

        it "includes target_wallet_code in grouped_by_values" do
          allow(BillableMetrics::Aggregations::CountService).to receive(:new).and_return(count_service)

          agg_service.call

          expect(BillableMetrics::Aggregations::CountService).to have_received(:new)
            .with(
              event_store: an_instance_of(Events::Stores::PostgresStore),
              metered_item:,
              billing_context: subscription_context,
              boundaries: aggregation_boundaries,
              initial_value: nil,
              initial_period: nil,
              filters: {
                event: common_event,
                charge_id: charge.id,
                grouped_by_values: {"target_wallet_code" => "my_wallet"}
              }
            )

          expect(count_service).to have_received(:aggregate).with(
            options: {free_units_per_events: 0, free_units_per_total_aggregation: 0}
          )
        end
      end

      describe "when charge filter is present" do
        let(:charge_filter) { create(:charge_filter, charge:) }
        let(:filter) { create(:billable_metric_filter, billable_metric: charge.billable_metric) }

        let(:filter_value) do
          create(
            :charge_filter_value,
            charge_filter:,
            billable_metric_filter: filter,
            values: [filter.values.first]
          )
        end

        before { filter_value }

        it "delegates to the count aggregation service" do
          allow(BillableMetrics::Aggregations::CountService).to receive(:new).and_return(count_service)

          agg_service.call

          expect(BillableMetrics::Aggregations::CountService).to have_received(:new)
            .with(
              event_store: an_instance_of(Events::Stores::PostgresStore),
              metered_item:,
              billing_context: subscription_context,
              boundaries: aggregation_boundaries,
              initial_value: nil,
              initial_period: nil,
              filters: {
                event: common_event,
                charge_id: charge.id,
                charge_filter:,
                matching_filters: charge_filter.to_h,
                ignored_filters: []
              }
            )

          expect(count_service).to have_received(:aggregate).with(
            options: {free_units_per_events: 0, free_units_per_total_aggregation: 0}
          )
        end
      end
    end

    describe "when sum aggregation" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type:, field_name: "item_id") }
      let(:aggregation_type) { "sum_agg" }
      let(:sum_service) { instance_double(BillableMetrics::Aggregations::SumService, aggregate: agg_result) }
      let(:properties) do
        {"free_units_per_events" => "3", "free_units_per_total_aggregation" => "50"}
      end

      it "delegates to the sum aggregation service" do
        allow(BillableMetrics::Aggregations::SumService).to receive(:new).and_return(sum_service)

        agg_service.call

        expect(BillableMetrics::Aggregations::SumService).to have_received(:new)
          .with(
            event_store: an_instance_of(Events::Stores::PostgresStore),
            metered_item:,
            billing_context: subscription_context,
            boundaries: aggregation_boundaries,
            initial_value: nil,
            initial_period: nil,
            filters: {
              event: common_event,
              charge_id: charge.id
            }
          )

        expect(sum_service).to have_received(:aggregate).with(
          options: {free_units_per_events: 3, free_units_per_total_aggregation: 50}
        )
      end
    end

    describe "when unique_count aggregation" do
      let(:billable_metric) { create(:billable_metric, organization:, aggregation_type:, field_name: "item_id") }
      let(:aggregation_type) { "unique_count_agg" }
      let(:unique_count_service) do
        instance_double(BillableMetrics::Aggregations::UniqueCountService, aggregate: agg_result)
      end

      it "delegates to the sum aggregation service" do
        allow(BillableMetrics::Aggregations::UniqueCountService).to receive(:new).and_return(unique_count_service)

        agg_service.call

        expect(BillableMetrics::Aggregations::UniqueCountService).to have_received(:new)
          .with(
            event_store: an_instance_of(Events::Stores::PostgresStore),
            metered_item:,
            billing_context: subscription_context,
            boundaries: aggregation_boundaries,
            initial_value: nil,
            initial_period: nil,
            filters: {
              event: common_event,
              charge_id: charge.id
            }
          )

        expect(unique_count_service).to have_received(:aggregate).with(
          options: {free_units_per_events: 0, free_units_per_total_aggregation: 0}
        )
      end
    end

    describe "when recurring sum aggregation with a snapshot of the previous period" do
      let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:, field_name: "value") }
      let(:period_start) { subscription.started_at.beginning_of_month + 1.month }
      let(:snapshot_watermark) { period_start + 1.hour }
      let(:boundaries) do
        BillingPeriodBoundaries.new(
          from_datetime: period_start,
          to_datetime: period_start.end_of_month,
          charges_from_datetime: period_start,
          charges_to_datetime: period_start.end_of_month,
          charges_duration: 30,
          timestamp: period_start.end_of_month.to_i
        )
      end
      let(:event) { create_event(timestamp: period_start + 2.days, value: 5) }

      def create_event(timestamp:, value:, region: "eu", created_at: timestamp)
        create(:event, organization:, external_subscription_id: subscription.external_id, code: billable_metric.code,
          timestamp:, created_at:, properties: {value:, region:})
      end

      def create_snapshot(units:, grouped_by: {}, charge_filter: nil)
        create(:recurring_aggregation_snapshot, organization:, subscription:, charge:, charge_filter:, grouped_by:, units:,
          events_count: 1, to_datetime: period_start - 1.second, watermark: snapshot_watermark)
      end

      before do
        organization.enable_feature_flag!(:persisted_recurring_values)

        create_event(timestamp: subscription.started_at + 1.day, value: 10)
        # Dated in the snapshot period, ingested after its watermark
        create_event(timestamp: subscription.started_at + 2.days, value: 7, created_at: snapshot_watermark + 1.minute)
      end

      context "without a snapshot" do
        it "reads the full history" do
          expect(agg_service.call.aggregation).to eq(10 + 7 + 5)
        end
      end

      context "with a snapshot" do
        before { create_snapshot(units: 100) }

        it "adds the events the snapshot did not count to its units" do
          expect(agg_service.call.aggregation).to eq(100 + 7 + 5)
        end

        context "with the skip_recurring_aggregation_snapshots feature flag" do
          before { organization.enable_feature_flag!(:skip_recurring_aggregation_snapshots) }

          it "reads the full history" do
            expect(agg_service.call.aggregation).to eq(10 + 7 + 5)
          end
        end
      end

      context "with pricing group keys" do
        let(:charge) do
          create(:standard_charge, billable_metric:, pay_in_advance: true,
            properties: {"amount" => "1", "pricing_group_keys" => ["region"]})
        end
        let(:properties) { charge.properties }

        before do
          create_snapshot(units: 100, grouped_by: {"region" => "eu"})
          create_snapshot(units: 50, grouped_by: {"region" => "us"})
        end

        it "starts from the snapshot of the event group" do
          expect(agg_service.call.aggregation).to eq(100 + 7 + 5)
        end

        context "when the event group had no usage at the end of the previous period" do
          let(:event) { create_event(timestamp: period_start + 2.days, value: 5, region: "apac") }

          before do
            # Only a full scan counts it: the snapshots of the period hold every group with usage
            create_event(timestamp: subscription.started_at + 1.day, value: 3, region: "apac")
            create_event(timestamp: subscription.started_at + 2.days, value: 2, region: "apac", created_at: snapshot_watermark + 1.minute)
          end

          it "starts the group from zero and only reads the events the period did not count" do
            expect(agg_service.call.aggregation).to eq(2 + 5)
          end
        end

        context "when the event sends a blank group value" do
          let(:event) { create_event(timestamp: period_start + 2.days, value: 5, region: "") }

          before { create_snapshot(units: 40, grouped_by: {"region" => nil}) }

          it "starts from the snapshot of the missing value, as the stores group them together" do
            expect(agg_service.call.aggregation).to eq(40 + 5)
          end
        end
      end

      context "with charge filters" do
        let(:edited_at) { snapshot_watermark - 1.day }
        let(:billable_metric_filter) do
          create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us], updated_at: edited_at)
        end
        let(:eu_filter) { create(:charge_filter, charge:, created_at: edited_at, updated_at: edited_at) }
        let(:charge_filter) { eu_filter }

        before do
          create(:charge_filter_value, charge_filter: eu_filter, billable_metric_filter:, values: ["eu"],
            created_at: edited_at, updated_at: edited_at)
          create_snapshot(units: 100, charge_filter: eu_filter)
          create_snapshot(units: 30)
        end

        it "starts from the snapshot of the event filter" do
          expect(agg_service.call.aggregation).to eq(100 + 7 + 5)
        end

        context "when the event matches no filter" do
          let(:charge_filter) { ChargeFilter.new(charge:) }
          let(:event) { create_event(timestamp: period_start + 2.days, value: 5, region: "us") }

          before do
            create_event(timestamp: subscription.started_at + 2.days, value: 2, region: "us", created_at: snapshot_watermark + 1.minute)
          end

          it "starts from the snapshot of the default bucket" do
            expect(agg_service.call.aggregation).to eq(30 + 2 + 5)
          end
        end
      end

      context "when the charge accepts target wallets", :premium do
        let(:charge) { create(:standard_charge, billable_metric:, pay_in_advance: true, accepts_target_wallet: true) }
        let(:event) do
          create(:event, organization:, external_subscription_id: subscription.external_id, code: billable_metric.code,
            timestamp: period_start + 2.days, properties: {value: 5, target_wallet_code: "first"})
        end

        before do
          organization.update!(premium_integrations: ["events_targeting_wallets"])
          create_snapshot(units: 100, grouped_by: {"target_wallet_code" => "first"})
          create_snapshot(units: 50, grouped_by: {"target_wallet_code" => "second"})
        end

        it "starts from the snapshot of the event wallet" do
          expect(agg_service.call.aggregation).to eq(100 + 5)
        end

        context "when the event targets no wallet" do
          let(:event) { create_event(timestamp: period_start + 2.days, value: 5) }

          it "starts from the snapshots of every wallet, as it reads the events of every wallet" do
            expect(agg_service.call.aggregation).to eq(100 + 50 + 7 + 5)
          end
        end
      end
    end
  end
end
