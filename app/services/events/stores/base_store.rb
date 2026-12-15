# frozen_string_literal: true

module Events
  module Stores
    class BaseStore
      # Unicode White_Space, as Ruby's `blank?`: `[[:space:]]` is ASCII-only in RE2 and locale-dependent in PostgreSQL
      BLANK_VALUE_CHARS = [*0x09..0x0D, 0x20, 0x85, 0xA0, 0x1680, *0x2000..0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000]
        .map { it.chr(Encoding::UTF_8) }.freeze

      # Matches the values Ruby's `blank?` reads as missing, so SQL groups them like `build_groups`
      BLANK_VALUE_PATTERN = "^[#{BLANK_VALUE_CHARS.join}]*$"

      AggregationResult = Data.define(
        :value,
        :events_count
      )

      # NOTE: result of a grouped aggregation. Mirrors AggregationResult but also
      #       carries the group it belongs to.
      GroupedAggregationResult = Data.define(
        :groups,
        :value,
        :events_count
      ) do
        def to_grouped_hash
          {groups:, value:}
        end
      end

      # NOTE: result of a weighted_sum aggregation. Unlike AggregationResult it also
      #       carries the variation (sum of the real events) alongside the weighted value.
      WeightedAggregationResult = Data.define(
        :value,       # weighted aggregation (units per second)
        :variation,   # sum of real events (initial_value already subtracted)
        :events_count
      )

      # NOTE: grouped variant of WeightedAggregationResult.
      GroupedWeightedAggregationResult = Data.define(
        :groups,
        :value,
        :variation,
        :events_count
      ) do
        def to_grouped_hash
          {groups:, value:}
        end
      end

      # NOTE: result of a prorated_sum aggregation. Unlike AggregationResult it also
      #       carries the raw, non-prorated value alongside the events count
      ProratedAggregationResult = Data.define(
        :value,           # non-prorated sum
        :prorated_value,  # prorated sum (value * ratio)
        :events_count
      )

      # NOTE: grouped variant of ProratedAggregationResult.
      GroupedProratedAggregationResult = Data.define(
        :groups,
        :value,
        :prorated_value,
        :events_count
      )

      # NOTE: result of a recurring sum. The `snapshot_*` fields only cover the events ingested up to
      #       the watermark, as the next period counts the later ones.
      RecurringAggregationResult = Data.define(
        :value,
        :snapshot_value,
        :events_count,
        :snapshot_events_count
      )

      # NOTE: grouped variant of RecurringAggregationResult.
      GroupedRecurringAggregationResult = Data.define(
        :groups,
        :value,
        :snapshot_value,
        :events_count,
        :snapshot_events_count
      ) do
        def to_grouped_hash
          {groups:, value:}
        end
      end

      def initialize(billing_context:, boundaries:, code: nil, filters: {})
        @code = code
        @billing_context = billing_context
        @boundaries = boundaries

        @filters = filters

        @grouped_by = filters[:grouped_by]
        @grouped_by_values = filters[:grouped_by_values]

        @charge_id = filters[:charge_id]
        @charge_filter_id = filters[:charge_filter]&.id
        @matching_filters = filters[:matching_filters] || {}
        @ignored_filters = filters[:ignored_filters] || []

        @aggregation_property = nil
        @numeric_property = false
        @use_from_boundary = true
      end

      def grouped_by_values?
        grouped_by_values.present?
      end

      def precomputed?
        false
      end

      def with_grouped_by_values(grouped_by_values, &block)
        previous_grouped_by_values = @grouped_by_values
        return yield block if grouped_by_values.nil?

        @grouped_by_values = grouped_by_values
        yield block
      ensure
        @grouped_by_values = previous_grouped_by_values
      end

      # NOTE: mints a sibling store for another window, aggregating the same property.
      #       `use_from_boundary` is left to the caller: a window with no lower bound must
      #       not apply one.
      def for_window(filters: nil, **boundaries)
        store = self.class.new(code:, billing_context:, boundaries:, filters: filters || self.filters)

        store.aggregation_property = aggregation_property
        store.numeric_property = numeric_property
        store
      end

      def events(force_from: false)
        raise NotImplementedError
      end

      def events_values(limit: nil, force_from: false)
        raise NotImplementedError
      end

      def last_event
        raise NotImplementedError
      end

      # `ingested_after` narrows the read to the events ingested after that time, for callers
      # keeping an earlier answer up to date (see BillingPeriodFilters::IncrementalCombinations).
      def distinct_codes_and_property_combinations(codes:, filter_keys:, include_all_history: false, with_last_seen_at: true, ingested_after: nil)
        []
      end

      def prorated_events_values(total_duration)
        raise NotImplementedError
      end

      # The cutoff limits which deltas are read, not how long they contribute.
      def weighted_events_values
        raise NotImplementedError
      end

      def count
        raise NotImplementedError
      end

      def grouped_count
        raise NotImplementedError
      end

      def max(with_count: true)
        raise NotImplementedError
      end

      def grouped_max(columns = grouped_by, with_count: true)
        raise NotImplementedError
      end

      def last(with_count: true)
        raise NotImplementedError
      end

      def grouped_last(with_count: true)
        raise NotImplementedError
      end

      def sum(with_count: true)
        raise NotImplementedError
      end

      def grouped_sum(with_count: true)
        raise NotImplementedError
      end

      def sum_precise_total_amount_cents
        raise NotImplementedError
      end

      def grouped_sum_precise_total_amount_cents
        raise NotImplementedError
      end

      # NOTE: sum of a recurring metric. Without a period, it covers the full history. With the period
      #       of the latest snapshots, it only covers what they did not count: the events dated after
      #       it, and the late events dated before it but ingested after its watermark.
      #       `watermark` bounds the snapshot_value of the snapshot to persist for this period.
      def recurring_sum(watermark:, period: nil)
        raise NotImplementedError
      end

      def grouped_recurring_sum(watermark:, period: nil)
        raise NotImplementedError
      end

      # NOTE: whether an event dated up to the end of `period` was ingested after its watermark. The
      #       snapshots of the period missed it, so only the events can add it to the next periods.
      def late_ingestion?(period)
        raise NotImplementedError
      end

      # NOTE: whether an event dated up to the end of `period` and ingested after its watermark re-sends one
      #       ingested by it. The snapshots of the period hold the first copy, so the delta would count it twice.
      def resent_after_watermark?(period)
        raise NotImplementedError
      end

      def prorated_sum(period_duration:, persisted_duration: nil)
        raise NotImplementedError
      end

      # A store keeping its rows between computations answers a sum cheaper than a snapshot delta.
      def incremental_sum?
        false
      end

      def grouped_prorated_sum(period_duration:, persisted_duration: nil)
        raise NotImplementedError
      end

      # NOTE: returns the breakdown of the sum grouped by date
      #       The result format will be an array of hash with the format:
      #       [{ date: Date.parse('2023-11-27'), value: 12.9 }, ...]
      def sum_date_breakdown
        raise NotImplementedError
      end

      def weighted_sum(initial_value: 0)
        raise NotImplementedError
      end

      def weighted_opening_units(initial_value:)
        return BigDecimal(0) if initial_value.to_d.zero?

        # PostgreSQL weights from the millisecond-aligned start through the end sentinel.
        milliseconds = ((to_datetime.ceil.to_r - from_datetime.to_r) * 1000).to_i
        initial_value.to_d * milliseconds / (charges_duration.days.to_i * 1000)
      end

      def grouped_weighted_sum(initial_values: [])
        raise NotImplementedError
      end

      def from_datetime
        period_start_boundary(boundaries[:from_datetime])
      end

      # The first instant a window starting at `datetime` counts: events are dated to the millisecond
      def period_start_boundary(datetime)
        datetime&.to_time&.floor(3)
      end

      def to_datetime
        boundaries[:to_datetime]
      end

      def charges_duration
        boundaries[:charges_duration]
      end

      def applicable_to_datetime
        boundaries[:max_timestamp] || to_datetime
      end

      # Values are quoted into the SQL before the named binds are replaced:
      # escape ":word" inside string literals so Rails does not read it as a bind.
      # SQL comments are matched too so an apostrophe in them does not open a literal.
      def sanitize_colon(query)
        query.gsub(/--[^\n]*|#{self.class::SQL_STRING_LITERAL}/) do |token|
          token.start_with?("'") ? token.gsub(/:(?=[a-zA-Z])/, "\\:") : token
        end
      end

      def timezone
        @timezone ||= customer.applicable_timezone
      end

      # NOTE: This method is used mainly for WeightedSumQuery and UniqueCountQuery.
      #
      # The idea is to identify when the grouped_by includes the presentation_by,
      # so we decide when to use the sorted_grouped_by (only grouped_by from filters) or sorted_properties (grouped_by + presentation_by).
      def with_presentation_by_in_grouped_by?
        return false if grouped_by.blank?

        filters[:presentation_by].present? && (grouped_by & filters[:presentation_by]).size.positive?
      end

      attr_accessor :numeric_property, :aggregation_property, :use_from_boundary, :grouped_by, :charge_id, :charge_filter_id

      attr_reader :code, :billing_context, :boundaries, :grouped_by_values, :filters, :matching_filters, :ignored_filters

      protected

      delegate :customer, to: :billing_context

      def build_aggregation_result(row)
        AggregationResult.new(
          value: row["value"] || 0,
          events_count: row["events_count"].presence&.to_i
        )
      end

      # NOTE: Build an AggregationResult for the `last` aggregation. Unlike
      #       build_aggregation_result it preserves a nil value (no event or no
      #       value on the last event) instead of defaulting to 0, and tolerates
      #       an empty row (when LIMIT 1 returns no row, events_count is 0).
      #       The value is returned as-is from the driver (numeric), consistent
      #       with sum/max/grouped_* which also don't cast.
      def build_last_aggregation_result(row, with_count: true)
        AggregationResult.new(
          value: row && row["value"],
          events_count: with_count ? (row && row["events_count"]).to_i : nil
        )
      end

      # NOTE: Build a ProratedAggregationResult from the raw query columns. Mirrors
      #       build_aggregation_result but also carries the prorated value.
      def build_prorated_aggregation_result(row)
        ProratedAggregationResult.new(
          value: row["value"] || 0,
          prorated_value: row["prorated_value"] || 0,
          events_count: row["events_count"].presence&.to_i
        )
      end

      # NOTE: grouped variant of build_prorated_aggregation_result.
      def build_grouped_prorated_aggregation_result(groups:, value:, prorated_value:, events_count:)
        GroupedProratedAggregationResult.new(
          groups:,
          value: value || 0,
          prorated_value: prorated_value || 0,
          events_count: events_count.presence&.to_i
        )
      end

      # NOTE: Build an AggregationResult for aggregations whose value already
      #       represents the number of aggregated events (count, unique_count).
      #       The value is reused as the events_count, avoiding a second count query.
      def build_aggregation_result_from_value(value)
        value ||= 0
        AggregationResult.new(value:, events_count: value)
      end

      # NOTE: same as build_aggregation_result_from_value but for grouped results:
      #       wraps {groups:, value:} hashes into GroupedAggregationResult,
      #       reusing each value as its events_count.
      def grouped_results_with_value_as_count(rows)
        rows.map do |row|
          GroupedAggregationResult.new(groups: row[:groups], value: row[:value], events_count: row[:value])
        end
      end

      # NOTE: builds a WeightedAggregationResult from the raw query columns.
      def build_weighted_aggregation_result(value:, variation_with_initial:, rows_count:, initial_value:)
        WeightedAggregationResult.new(
          value:,
          variation: variation_with_initial - (initial_value || 0).to_d, # Subtract initial value from variation
          events_count: [rows_count - 2, 0].max # Handle zero duration case
        )
      end

      # NOTE: Build the { column => value } groups hash used by grouped aggregation results.
      def build_groups(values, columns: grouped_by)
        columns.zip(values.map(&:presence)).to_h
      end

      def build_recurring_aggregation_result(row)
        RecurringAggregationResult.new(
          value: row["value"] || 0,
          snapshot_value: row["snapshot_value"] || 0,
          events_count: row["events_count"].to_i,
          snapshot_events_count: row["snapshot_events_count"].to_i
        )
      end

      def prepare_grouped_recurring_values(rows, columns: grouped_by)
        rows.map do |row|
          *groups, value, snapshot_value, events_count, snapshot_events_count = row.flatten

          GroupedRecurringAggregationResult.new(
            groups: build_groups(groups, columns:),
            value: value || 0,
            snapshot_value: snapshot_value || 0,
            events_count: events_count.to_i,
            snapshot_events_count: snapshot_events_count.to_i
          )
        end
      end

      # NOTE: grouped variant of build_weighted_aggregation_result.
      def build_grouped_weighted_result(groups:, value:, variation_with_initial:, rows_count:, initial_values:)
        initial_value = initial_values.find { |iv| iv[:groups] == groups }&.fetch(:value, 0)

        weighted = build_weighted_aggregation_result(
          value:,
          variation_with_initial:,
          rows_count:,
          initial_value:
        )

        GroupedWeightedAggregationResult.new(
          groups:,
          value: weighted.value,
          variation: weighted.variation,
          events_count: weighted.events_count
        )
      end
    end
  end
end
