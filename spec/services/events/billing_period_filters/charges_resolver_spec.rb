# frozen_string_literal: true

require "rails_helper"

RSpec.describe Events::BillingPeriodFilters::ChargesResolver do
  subject(:filter_targets) { resolver.filter_targets }

  let(:resolver) { described_class.new(subscription:, boundaries:) }
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) do
    create(:subscription, organization:, customer:, plan:, external_id: "subscription-id")
  end
  let(:billable_metric) { create(:sum_billable_metric, :recurring, organization:) }
  let(:charge) { create(:standard_charge, plan:, billable_metric:) }
  let(:billable_metric_filter) do
    create(:billable_metric_filter, billable_metric:, key: "region", values: %w[eu us])
  end
  let(:charge_filter) { create(:charge_filter, charge:) }
  let(:boundaries) do
    BillingPeriodBoundaries.new(
      from_datetime: Time.zone.parse("2026-09-01"),
      to_datetime: Time.zone.parse("2026-09-30 23:59:59"),
      charges_from_datetime: Time.zone.parse("2026-09-01"),
      charges_to_datetime: Time.zone.parse("2026-09-30 23:59:59"),
      charges_duration: 30.days,
      timestamp: Time.zone.parse("2026-09-30 23:59:59").to_i
    )
  end

  describe "#filter_targets" do
    it "memoizes filter targets by charge instance rather than charge id" do
      create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["eu"])
      create(
        :event,
        organization:,
        customer:,
        external_subscription_id: subscription.external_id,
        code: billable_metric.code,
        timestamp: boundaries.charges_from_datetime + 1.day,
        properties: {"region" => "eu"}
      )

      target_charges = []
      allow(Events::BillingPeriodFilters::FilterTarget).to receive(:from_charge).and_wrap_original do |method, charge:, filter: nil|
        target_charges << charge
        method.call(charge:, filter:)
      end

      filter_targets

      expect(target_charges.map(&:id)).to eq([charge.id, charge.id])
      expect(target_charges.map(&:object_id).uniq.size).to eq(2)
    end

    context "with filters on a recurring charge" do
      let(:charge_filters) { create_list(:charge_filter, 3, charge:) }
      let(:filter_value_queries) { [] }
      let(:record_query) do
        ->(*, payload) { filter_value_queries << payload[:sql] if payload[:sql].include?(%("charge_filter_values")) }
      end

      before do
        charge_filters.each do |filter|
          create(:charge_filter_value, charge_filter: filter, billable_metric_filter:, values: ["eu"])
        end
      end

      it "loads the filter values in a single query" do
        ActiveSupport::Notifications.subscribed(record_query, "sql.active_record") { filter_targets }

        expect(filter_targets[charge.target_key].keys).to match_array([*charge_filters.map(&:id), nil])
        expect(filter_value_queries.size).to eq(1)
      end
    end

    context "with a combinations cache TTL", cache: :memory do
      let(:resolver) { described_class.new(subscription:, boundaries:, combinations_cache_ttl:) }
      let(:other_resolver) { described_class.new(subscription:, boundaries:, combinations_cache_ttl:) }
      let(:combinations_cache_ttl) { 5.seconds }
      let(:billable_metric) { create(:sum_billable_metric, organization:) }
      let(:combination_queries) { [] }

      before do
        create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["eu"])
        create(
          :event,
          organization:,
          customer:,
          external_subscription_id: subscription.external_id,
          code: billable_metric.code,
          timestamp: boundaries.charges_from_datetime + 1.day,
          properties: {"region" => "eu"}
        )

        allow(Events::Stores::PostgresStore).to receive(:new).and_wrap_original do |build, **args|
          build.call(**args).tap do |store|
            allow(store).to receive(:distinct_codes_and_property_combinations).and_wrap_original do |query, **options|
              combination_queries << options
              query.call(**options)
            end
          end
        end
      end

      it "reuses the events store answer across resolvers" do
        expect(filter_targets).to match({charge.target_key => {charge_filter.id => be_present}})
        expect(other_resolver.filter_targets).to eq(filter_targets)
        expect(combination_queries.size).to eq(1)
      end

      it "queries the events store again once the entry expired" do
        filter_targets

        travel(6.seconds) { other_resolver.filter_targets }

        expect(combination_queries.size).to eq(2)
      end

      context "when other resolvers read the entry while it is being refilled" do
        let(:concurrent_resolver) { described_class.new(subscription:, boundaries:, combinations_cache_ttl:) }
        let(:concurrent_targets) { [] }

        before do
          filter_targets

          # The refill query runs another resolver first, which stands for a request arriving
          # while the refill is in flight.
          allow(Events::Stores::PostgresStore).to receive(:new).and_wrap_original do |build, **args|
            build.call(**args).tap do |store|
              allow(store).to receive(:distinct_codes_and_property_combinations).and_wrap_original do |query, **options|
                combination_queries << options
                concurrent_targets << concurrent_resolver.filter_targets if combination_queries.size == 2
                query.call(**options)
              end
            end
          end
        end

        it "serves them the expired answer instead of scanning again" do
          travel(6.seconds) { other_resolver.filter_targets }

          expect(concurrent_targets).to eq([filter_targets])
          expect(combination_queries.size).to eq(2)
        end
      end

      context "with another window" do
        let(:other_resolver) do
          described_class.new(subscription:, boundaries: other_boundaries, combinations_cache_ttl:)
        end
        let(:other_boundaries) do
          BillingPeriodBoundaries.new(
            from_datetime: Time.zone.parse("2026-08-01"),
            to_datetime: Time.zone.parse("2026-09-30 23:59:59"),
            charges_from_datetime: Time.zone.parse("2026-08-01"),
            charges_to_datetime: Time.zone.parse("2026-09-30 23:59:59"),
            charges_duration: 61.days,
            timestamp: Time.zone.parse("2026-09-30 23:59:59").to_i
          )
        end

        it "does not share the entry" do
          filter_targets
          other_resolver.filter_targets

          expect(combination_queries.size).to eq(2)
        end
      end

      context "with codes that would read the same once joined with commas" do
        let(:resolver) do
          described_class.new(subscription:, boundaries:, codes: [comma_metric.code], combinations_cache_ttl:)
        end
        let(:other_resolver) do
          described_class.new(subscription:, boundaries:, codes: [billable_metric.code, "other"], combinations_cache_ttl:)
        end
        # Same filter key as billable_metric, so only the codes tell the two queries apart.
        let(:comma_metric) { create(:sum_billable_metric, organization:, code: "#{billable_metric.code},other") }

        before do
          create(:billable_metric_filter, billable_metric: comma_metric, key: "region", values: %w[eu us])
          create(:standard_charge, plan:, billable_metric: comma_metric)
        end

        it "does not share the entry" do
          expect(filter_targets).to eq({})
          expect(other_resolver.filter_targets).to match({charge.target_key => {charge_filter.id => be_present}})
          expect(combination_queries.size).to eq(2)
        end
      end

      context "without a TTL" do
        let(:combinations_cache_ttl) { nil }

        it "queries the events store for every resolver" do
          filter_targets
          other_resolver.filter_targets

          expect(combination_queries.size).to eq(2)
        end
      end
    end

    context "with incremental combinations", cache: :memory do
      let(:resolver) { described_class.new(subscription:, boundaries:, incremental_combinations: true) }
      let(:next_resolver) { described_class.new(subscription:, boundaries:, incremental_combinations: true) }
      let(:billable_metric) { create(:sum_billable_metric, organization:) }
      let(:us_charge_filter) { create(:charge_filter, charge:) }
      let(:combination_queries) { [] }

      before do
        create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["eu"])
        create(:charge_filter_value, charge_filter: us_charge_filter, billable_metric_filter:, values: ["us"])
        create(
          :event,
          organization:,
          customer:,
          external_subscription_id: subscription.external_id,
          code: billable_metric.code,
          timestamp: boundaries.charges_from_datetime + 1.day,
          properties: {"region" => "eu"}
        )

        allow(Events::Stores::PostgresStore).to receive(:new).and_wrap_original do |build, **args|
          build.call(**args).tap do |store|
            allow(store).to receive(:distinct_codes_and_property_combinations).and_wrap_original do |query, **options|
              combination_queries << options
              query.call(**options)
            end
          end
        end

        filter_targets

        create(
          :event,
          organization:,
          customer:,
          external_subscription_id: subscription.external_id,
          code: billable_metric.code,
          timestamp: boundaries.charges_from_datetime + 2.days,
          properties: {"region" => "us"}
        )
      end

      it "keeps the filters found earlier and adds those of the events ingested since" do
        expect(filter_targets).to match({charge.target_key => {charge_filter.id => be_present}})
        expect(next_resolver.filter_targets).to match(
          {charge.target_key => {charge_filter.id => be_present, us_charge_filter.id => be_present}}
        )
      end

      it "only reads the events ingested since the previous read" do
        next_resolver.filter_targets

        expect(combination_queries.map { it[:ingested_after] }).to match([nil, be_present])
      end
    end

    context "with a charge served from the usage buckets" do
      let(:resolver) { described_class.new(subscription:, boundaries:, precomputed_filters:) }
      let(:precomputed_filters) { {charge => [nil, charge_filter.id]} }
      let(:billable_metric) { create(:sum_billable_metric, organization:) }
      let(:combination_queries) { [] }
      let(:queried_codes) { combination_queries.flat_map { it[:codes] } }

      before do
        create(:charge_filter_value, charge_filter:, billable_metric_filter:, values: ["eu"])

        allow(Events::Stores::PostgresStore).to receive(:new).and_wrap_original do |build, **args|
          build.call(**args).tap do |store|
            allow(store).to receive(:distinct_codes_and_property_combinations).and_wrap_original do |query, **options|
              combination_queries << options
              query.call(**options)
            end
          end
        end
      end

      it "records the filters the buckets hold usage for, without querying the events store" do
        expect(filter_targets).to eq({charge.target_key => {nil => nil, charge_filter.id => nil}})
        expect(combination_queries).to be_empty
      end

      context "with a delegated charge on the same code" do
        let(:delegated_charge) { create(:standard_charge, plan:, billable_metric:) }
        let(:event_timestamp) { boundaries.charges_from_datetime + 1.day }

        before do
          delegated_charge

          create(
            :event,
            organization:,
            customer:,
            external_subscription_id: subscription.external_id,
            code: billable_metric.code,
            timestamp: event_timestamp,
            properties: {"region" => "eu"}
          )
        end

        it "keeps the code in the query and leaves the served charge to the buckets" do
          expect(filter_targets).to match(
            {
              charge.target_key => {nil => nil, charge_filter.id => nil},
              delegated_charge.target_key => {nil => be_present}
            }
          )
          expect(queried_codes).to eq([billable_metric.code])
        end

        context "with the charge graph preloaded" do
          let(:resolver) { described_class.new(subscription:, boundaries:, codes:, precomputed_filters:) }
          let(:preloaded_resolver) do
            described_class.new(subscription:, boundaries:, codes:, precomputed_filters:, preloaded_charges:)
          end
          let(:codes) { [billable_metric.code] }
          let(:preloaded_charge_scope) { plan.charges }
          let(:preloaded_charges) do
            preloaded_charge_scope.includes(:billable_metric, filters: {values: :billable_metric_filter}).to_a
          end
          let(:unused_charge) { create(:standard_charge, plan:, billable_metric: create(:sum_billable_metric, organization:)) }
          let(:first_filter) { create(:charge_filter, charge: delegated_charge, updated_at: boundaries.charges_from_datetime) }
          let(:second_filter) { create(:charge_filter, charge: delegated_charge, updated_at: boundaries.charges_from_datetime + 1.day) }
          let(:instantiated) { [] }
          let(:preloaded_filter_targets) do
            subscriber = ->(*, payload) { instantiated << payload[:class_name] }
            ActiveSupport::Notifications.subscribed(subscriber, "instantiation.active_record") { preloaded_resolver.filter_targets }
          end

          before do
            create(:event, organization:, customer:, external_subscription_id: subscription.external_id,
              code: unused_charge.billable_metric.code, timestamp: event_timestamp)
            create(:charge_filter_value, charge_filter: first_filter, billable_metric_filter:, values: ["eu"])
            create(:charge_filter_value, charge_filter: second_filter, billable_metric_filter:, values: %w[eu us])
            preloaded_charges
          end

          it "matches the same ordered buckets without rehydrating charges or their filter graphs" do
            expect(preloaded_filter_targets).to eq(filter_targets)
            expect(preloaded_filter_targets.keys).to eq([charge.target_key, delegated_charge.target_key])
            expect(preloaded_filter_targets.fetch(charge.target_key)).to eq({nil => nil, charge_filter.id => nil})
            expect(preloaded_filter_targets.fetch(delegated_charge.target_key).keys).to eq([first_filter.id, second_filter.id])
            expect(instantiated & %w[Charge ChargeFilter ChargeFilterValue]).to be_empty
            expect(preloaded_charges.find { |item| item.id == unused_charge.id }.billable_metric.association(:filters)).not_to be_loaded
          end

          context "when only one of the charges on the same code is supplied" do
            let(:precomputed_filters) { {} }
            let(:preloaded_charge_scope) { plan.charges.where(id: delegated_charge.id) }

            it "returns targets only for the supplied charge" do
              expect(preloaded_filter_targets).to match(
                delegated_charge.target_key => {first_filter.id => be_present, second_filter.id => be_present}
              )
            end
          end

          context "when there are no events in the period" do
            let(:precomputed_filters) { {} }
            let(:event_timestamp) { boundaries.charges_to_datetime + 1.day }

            it "returns no targets without instantiating charges" do
              expect(preloaded_filter_targets).to eq({})
              expect(instantiated).not_to include("Charge")
            end
          end
        end
      end
    end
  end
end
