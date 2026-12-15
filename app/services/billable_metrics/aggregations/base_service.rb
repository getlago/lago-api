# frozen_string_literal: true

module BillableMetrics
  module Aggregations
    class BaseService < ::BaseService
      class Result < BaseResult[
        :aggregator, # Aggregator instance, used in some charge models
        :aggregations, # Array of aggregation result when in a grouped by scenario
        :aggregation, # Aggregation result computed using the event store
        :closing_units, # Max/Latest units to bill at segment close; nil uses the local aggregation
        :carryover_units, # Earlier segments' units after metric rounding, used only to price this group's tiers
        :carryover_variation, # Unrounded quantity entering this weighted segment from earlier segments of the obligation
        :breakdowns, # Array of breakdowns when presentation_by is used
        :grouped_by, # Pricing group keys applied to this aggregation result
        :current_usage_units, # Number of aggregated units when computing the current usage
        :count, # Number of events used to compute the aggregation
        :full_units_number, # Total number of aggregated units without proration
        :options, # Extra options passed to the charge models (running_total, aggregation...)
        # Sum aggregation fields
        :precise_total_amount_cents, # Sum of events precise amount cents when billable metric is configured to use it
        # Weighted sum aggregation fields
        :total_aggregated_units, # Total number of active units for a weighted sum aggregation
        :variation, # Number of new active units on the current period for a weighted sum aggregation
        # Custom aggregation fields
        :current_amount, # Current amount computed in a custom aggregation scenario
        :custom_aggregation, # Custom aggregation result (Hash with total_units, and amount fields)
        # Pay in advance fields
        :pay_in_advance_event, # Event that is triggering a pay in advance aggregation
        :pay_in_advance_aggregation, # Aggregation result for a single pay in advance event
        :pay_in_advance_count_delta, # Event-count contribution used to price the triggering event
        :pay_in_advance_breakdowns, # Breakdown result for a single pay in advance event
        :pay_in_advance_precise_total_amount_cents, # Precise total amount in cents when in a pay in advance scenario
        # Cached aggregation fields
        :current_aggregation, # Current total aggregation cached in a pay in advance scenario (billing and current usage)
        :max_aggregation, # Maximum aggregation result cached in a pay in advance scenario (billing and current usage)
        :max_aggregation_with_proration, # Similar to max_aggregation but with proration on billing period applied
        :units_applied, # Number of units applied by the event and cached in a pay in advance scenario (billing and current usage)
        :recurring_updated_at, # Date when the recurring cached aggregation was updated
        # Recurring aggregation snapshot fields
        :recurring_units, # Cumulative units of a recurring metric at the end of the period, before rounding
        :recurring_events_count, # Number of events behind recurring_units, only set for a sum
        :recurring_breakdowns # Units of each presentation group at the end of the period, only set for a weighted sum
      ]
        def billable_units = closing_units || aggregation
      end

      PerEventAggregationResult = BaseResult[:event_aggregation]

      def self.null_result(result, grouped_by_keys: nil, apply_aggregation: false)
        if apply_aggregation && grouped_by_keys.present?
          result.aggregations = [null_result(Result.new, grouped_by_keys: grouped_by_keys)]
        else
          result.grouped_by = grouped_by_keys.index_with { nil } if grouped_by_keys
          result.aggregation = 0
          result.count = 0
          result.current_usage_units = 0
          result.options = {running_total: []}
        end
        result
      end

      # initial_value and initial_period: snapshots and period of RecurringAggregationSnapshots::FetchService.
      # Without a period a recurring aggregation scans the full history; with one, a missing group had no usage.
      # initial_snapshots: a callable returning that service's result instead, called on the first read so that
      # an aggregator served from the cache or the usage buckets fetches nothing.
      def initialize(event_store:, metered_item:, billing_context:, boundaries:, filters: {}, bypass_aggregation: false, initial_value: nil, initial_period: nil, initial_snapshots: nil)
        super(nil)
        @event_store = event_store
        @metered_item = metered_item
        @billing_context = billing_context

        @filters = filters
        @charge_filter = filters[:charge_filter]
        @event = filters[:event]
        @grouped_by = filters[:grouped_by]
        @grouped_by_values = filters[:grouped_by_values]
        @presentation_by = filters[:presentation_by]
        @uniq_grouped_by_and_presentation_by = ((grouped_by || []) + (presentation_by || [])).uniq

        @boundaries = boundaries

        @bypass_aggregation = bypass_aggregation
        @initial_value = initial_value
        @initial_period = initial_period
        @initial_snapshots = initial_snapshots

        result.aggregator = self
        result.pay_in_advance_event = event if event
      end

      def aggregate(options: {}, cycle_usage_tracker: BillingSegments::EMPTY_CYCLE_USAGE_TRACKER)
        @carryover_variations = if cycle_usage_tracker.carryover_variation?
          cycle_usage_tracker.opening_variations(metered_item:)
        end

        if grouped_by.present?
          compute_grouped_by_aggregation(options:)
          if metered_item.dynamic?
            compute_grouped_by_precise_total_amount_cents(options:)
          end
        else
          compute_aggregation(options:)
          if metered_item.dynamic?
            compute_precise_total_amount_cents(options:)
          end
        end

        return result if result.failure?

        groups = result.aggregations || [result]
        apply_carryover_variation(groups, cycle_usage_tracker) if cycle_usage_tracker.carryover_variation?
        apply_closing_values(groups, cycle_usage_tracker) if cycle_usage_tracker.apply_closing_values?(groups:)
        groups.each { apply_rounding(it) }
        apply_carryover_units(groups, cycle_usage_tracker) if cycle_usage_tracker.apply_carry_over?
        result
      end

      def compute_aggregation(options: {})
        raise NotImplementedError
      end

      def compute_grouped_by_aggregation(options: {})
        raise NotImplementedError
      end

      def compute_precise_total_amount_cents(options: {})
        raise NotImplementedError
      end

      def compute_grouped_by_precise_total_amount_cents(options: {})
        raise NotImplementedError
      end

      # NOTE:
      # - With include_event_value: true, the current event (not yet persisted) will be included in the list of event values
      #   Used only for estimate_fees.
      # - With exclude_event: true, the current event (persisted) will be excluded from the list of event values
      #   Used only for in advance billing
      def per_event_aggregation(exclude_event: false, include_event_value: false, grouped_by_values: nil, **options)
        PerEventAggregationResult.new.tap do |result|
          result.event_aggregation = if should_bypass_aggregation?
            []
          else
            event_store.with_grouped_by_values(grouped_by_values) do
              compute_per_event_aggregation(exclude_event:, include_event_value:, **options)
            end
          end
        end
      end

      # Exposes a null result that carries this aggregator instance, so downstream charge models
      # can dispatch `per_event_aggregation` through the real aggregator rather than nil.
      def empty_results
        self.class.null_result(result, grouped_by_keys: grouped_by, apply_aggregation: true)
        result
      end

      delegate :precomputed?, to: :event_store

      protected

      attr_reader :carryover_variations

      def snapshot_read_error?(error)
        error.equal?(@snapshot_read_error)
      end

      attr_accessor :event_store,
        :metered_item,
        :billing_context,
        :filters,
        :charge_filter,
        :event,
        :boundaries,
        :grouped_by,
        :grouped_by_values,
        :presentation_by,
        :bypass_aggregation,
        :uniq_grouped_by_and_presentation_by

      delegate :billable_metric, to: :metered_item

      delegate :customer, to: :billing_context

      def initial_value
        load_initial_snapshots
        @initial_value
      end

      def initial_period
        load_initial_snapshots
        @initial_period
      end

      def initial_period_stale?
        load_initial_snapshots
        @initial_period_stale == true
      end

      def from_datetime
        boundaries[:from_datetime]
      end

      def to_datetime
        boundaries[:to_datetime]
      end

      def event_value
        return unless event

        (event.properties || {})[billable_metric.field_name] || 0
      end

      def build_pay_in_advance_breakdowns(value:)
        return [] unless event
        return [] if event.properties.blank?

        groups = uniq_grouped_by_and_presentation_by.index_with { event.properties[it] }

        [{groups:, value: BigDecimal(value.to_s)}]
      end

      def handle_in_advance_current_usage(total_aggregation, target_result: result)
        cached_aggregation = find_cached_aggregation(
          with_from_datetime: from_datetime,
          with_to_datetime: to_datetime,
          grouped_by: target_result.grouped_by
        )

        if cached_aggregation
          aggregation = total_aggregation -
            BigDecimal(cached_aggregation.current_aggregation) +
            BigDecimal(cached_aggregation.max_aggregation)

          target_result.aggregation = aggregation
        else
          target_result.aggregation = total_aggregation
        end

        target_result.current_usage_units = total_aggregation

        target_result.aggregation = 0 if target_result.aggregation.negative?
        target_result.current_usage_units = 0 if target_result.current_usage_units.negative?
      end

      def should_bypass_aggregation?
        return false if billable_metric.recurring?
        return false if carryover_variations.present?
        return false if precomputed?

        bypass_aggregation
      end

      def empty_result
        self.class.null_result(result)
      end

      # This method fetches the latest cached aggregation in current period. If such a record exists we know that
      # previous aggregation and previous maximum aggregation are stored there. Fetching these values
      # would help us in pay in advance value calculation without iterating through all events in current period
      def find_cached_aggregation(with_from_datetime:, with_to_datetime:, grouped_by: nil)
        query = CachedAggregation
          .where(organization_id: billable_metric.organization_id)
          .where(external_subscription_id: billing_context.external_id)
          .where(metered_item.cached_aggregation_identity)
          .from_datetime(with_from_datetime)
          .to_datetime(with_to_datetime)
          .where(grouped_by: grouped_by.presence || {})
          .order(timestamp: :desc, created_at: :desc)

        query = query.where.not(event_transaction_id: event.transaction_id) if event.present?
        query = query.where(charge_filter_id: charge_filter.id) if charge_filter

        query.first
      end

      def apply_carryover_units(groups, usage_carryover)
        groups = [] if should_bypass_aggregation?
        usage_carryover.each_opening_balance(metered_item:, groups:) { |group, units| group.carryover_units = units }
      end

      def apply_carryover_variation(groups, usage_carryover)
        groups = groups.reject { it.variation.nil? }
        usage_carryover.each_opening_balance(metered_item:, groups:) { |group, variation| group.carryover_variation = variation }
      end

      def apply_closing_values(groups, closing_values)
        priced_groups = []
        closing_values.each_closing_value(metered_item:, groups:) do |group, value, key, count|
          group ||= carried_group(key)
          group.closing_units = value
          group.count = count unless count.nil?
          priced_groups << group
        end
        groups.replace(priced_groups) unless priced_groups.empty?
      end

      def carried_group(key)
        group = Result.new
        group.grouped_by = key
        group.aggregation = 0
        group.count = 0
        group.options = {}
        group
      end

      def apply_rounding(result)
        return if billable_metric.rounding_function.blank?
        return if event.present? # Rouding does not apply to the in advance billing

        result.aggregation = rounded_units(result.aggregation)
        result.closing_units = rounded_units(result.closing_units) unless result.closing_units.nil?
        result.full_units_number = rounded_units(result.full_units_number) if result.full_units_number.present?
        result.current_usage_units = rounded_units(result.current_usage_units) if result.current_usage_units.present?
      end

      def rounded_units(units)
        ApplyRoundingService.call(billable_metric:, units:).units
      end

      def load_initial_snapshots
        return unless @initial_snapshots

        fetched = @initial_snapshots.call
        @initial_snapshots = nil
        @initial_value = fetched&.snapshots
        @initial_period = fetched&.period
        @initial_period_stale = fetched&.stale
      rescue ActiveRecord::StatementInvalid => e
        @snapshot_read_error = e
        raise
      end

      # The snapshots are read lazily, inside the rescue of the aggregation: their failure is not
      # an event aggregation failure, so it raises as it did when they were read before aggregating.
      def fail_aggregation!(error)
        if snapshot_read_error?(error)
          raise error
        else
          result.service_failure!(code: "aggregation_failure", message: error.message)
        end
      end
    end
  end
end
