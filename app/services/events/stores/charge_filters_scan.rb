# frozen_string_literal: true

module Events
  module Stores
    # Aggregates the filters of a charge in a few reads of its events, one per batch of filters.
    #
    # Each filter's store reads the whole window of the subscription and the code to keep the
    # events its filter matches, so a charge with N filters read the same rows N+1 times. Here
    # every event is attributed to the filters of a batch in the same pass, with the conditions
    # the filter stores apply (ClickhouseStore#filters_condition_sql), and the rows are grouped by
    # filter.
    #
    # An event counts in every filter of the batch whose conditions it meets, as it does in the
    # filter stores: the attribution is an ARRAY JOIN over the matching filters, not an exclusive
    # multiIf, and it is the ignored filters of each condition that bill an event on one filter.
    #
    # Only the filters the billing period pre-filter found events for are read, when the caller
    # gives them: on a charge with thousands of filters, few of them see usage in a period, and
    # attributing every event to the others would cost far more than their own queries, which are
    # never run.
    #
    # The groups are the union of the pricing group keys of every filter, and each filter's store
    # combines the rows back to its own keys, which count, sum, max and latest allow: a sum of
    # sums, a max of maxes, the latest of the latest values.
    class ChargeFiltersScan
      include Events::Stores::Utils::ClickhouseSqlHelpers

      SUPPORTED_AGGREGATION_TYPES = %w[count_agg sum_agg].freeze

      # Only read with the incremental cache, so that the organizations reading the charges with
      # filters in one scan keep their max and latest charges on the filter stores.
      INCREMENTAL_AGGREGATION_TYPES = %w[count_agg sum_agg max_agg latest_agg].freeze

      # The store calls each aggregation type is answered for. The rows of a charge hold the value
      # its aggregation needs, a max for a max charge, so they answer no other.
      OPERATIONS = {
        "count_agg" => %i[count sum],
        "sum_agg" => %i[count sum recurring_sum],
        "max_agg" => %i[count max],
        "latest_agg" => %i[count last]
      }.freeze

      # Every filter adds its condition to the query and to the work done on each event, so
      # filters are read in batches: a query stays the size of the filter stores' ones, however
      # many filters the charge holds, and only the batches holding a filter to aggregate are read.
      FILTERS_PER_SCAN = 100

      # A pre-grouped scan evaluates the conditions once per combination of properties instead of
      # once per event, so a larger batch costs little and saves whole reads of the events.
      FILTERS_PER_PREGROUPED_SCAN = 300

      # The aggregates a pre-grouped scan can sum over the combinations of properties.
      PREGROUPED_AGGREGATION_TYPES = %w[count_agg sum_agg].freeze

      # The default filter is not persisted: it has no id to attribute its events to.
      DEFAULT_FILTER_KEY = "default"

      Bucket = Data.define(:key, :matching_filters, :ignored_filters)

      # The aggregates of a filter's events sharing the same groups. `value` is the sum of their
      # values, or their max, or the value of the latest of them, which `timestamp` (epoch
      # milliseconds) dates. A max or a latest value is nil when the events have none.
      Row = Data.define(:groups, :value, :events_count, :timestamp) do
        def initialize(groups:, value:, events_count:, timestamp: nil)
          super
        end
      end

      # The rows of a recurring sum, which also hold the value of the events ingested up to the
      # watermark of the snapshot the computation persists (see BaseStore#recurring_sum).
      RecurringRow = Data.define(:groups, :value, :snapshot_value, :events_count, :snapshot_events_count)

      # A charge without filters only has the default bucket, which its own store reads as cheaply.
      # The scan only takes one when it keeps its rows between computations (see IncrementalCache).
      def self.supported_charge?(charge, incremental: false)
        return false if charge.nil?

        types = incremental ? INCREMENTAL_AGGREGATION_TYPES : SUPPORTED_AGGREGATION_TYPES

        types.include?(charge.billable_metric.aggregation_type) &&
          !charge.prorated? &&
          (incremental || charge.filters.size.positive?)
      end

      # The rows of the same groups read apart (in batches or windows) as one.
      def self.combine(aggregation_type, groups, rows)
        events_count = rows.sum(0, &:events_count)

        case aggregation_type
        when "max_agg"
          Row.new(groups:, value: rows.filter_map(&:value).max, events_count:)
        when "latest_agg"
          latest = rows.max_by(&:timestamp)
          Row.new(groups:, value: latest&.value, events_count:, timestamp: latest&.timestamp)
        else
          Row.new(groups:, value: rows.sum(BigDecimal(0), &:value), events_count:)
        end
      end

      # `filter_ids` are the filters to aggregate, `nil` standing for the default bucket as in the
      # pre-filter. Without them every filter of the charge is read.
      #
      # With an `incremental` cache, the events older than its cut are answered from the rows it
      # kept and only the most recent ones are read (see IncrementalCache).
      #
      # With `pregrouped`, a count or sum charge aggregates its events by the properties its filters
      # read before attributing them (see #pregrouped_events_sql).
      def initialize(charge:, filter_ids: nil, incremental: nil, pregrouped: false)
        @charge = charge
        @filter_keys = filter_ids&.to_set { filter_key(it) }
        @incremental = incremental
        @pregrouped = pregrouped && PREGROUPED_AGGREGATION_TYPES.include?(aggregation_type)
        @buckets = {}
        @rows = {}
        @resent = {}
      end

      # Only the calls the filter's own store would answer the same way: the scan is built from
      # the charge, so a store whose conditions were changed by its caller (a group filter on the
      # usage for instance) or which groups by a key the scan does not read keeps its own query.
      def covers?(store, operation = :count)
        return false unless OPERATIONS.fetch(aggregation_type, []).include?(operation)

        same_conditions?(store) && (store.grouped_by || []).all? { group_keys.include?(it) }
      end

      # The late events of a filter do not depend on its groups or on the aggregation type.
      def covers_late_events?(store)
        same_conditions?(store)
      end

      # ClickhouseStore#late_ingestion? of the filter's store, from one read of the late events of its batch.
      def late_ingestion?(store, period)
        late_filter_keys(store, period).include?(filter_key(store.charge_filter_id))
      end

      # ClickhouseStore#resent_after_watermark?, which does not depend on the filter: the same read answers it.
      def resent_after_watermark?(store, period)
        key = [store.applicable_to_datetime, period]
        late_filter_keys(store, period) unless @resent.key?(key)

        @resent.fetch(key)
      end

      def incremental?
        incremental.present?
      end

      def count(store)
        events_count = rows_for(store).sum(0, &:events_count)

        BaseStore::AggregationResult.new(value: events_count, events_count:)
      end

      def sum(store, with_count: true)
        rows = rows_for(store)

        BaseStore::AggregationResult.new(
          value: rows.sum(BigDecimal(0), &:value),
          events_count: (rows.sum(0, &:events_count) if with_count)
        )
      end

      # Mirrors ClickhouseStore#grouped_count, which returns the count as a decimal value and
      # reuses it as the events count.
      def grouped_count(store)
        grouped_rows_for(store).map do |groups, rows|
          value = BigDecimal(rows.sum(0, &:events_count))

          BaseStore::GroupedAggregationResult.new(groups:, value:, events_count: value)
        end
      end

      def grouped_sum(store, with_count: true)
        grouped_rows_for(store).map do |groups, rows|
          BaseStore::GroupedAggregationResult.new(
            groups:,
            value: rows.sum(BigDecimal(0), &:value),
            events_count: (rows.sum(0, &:events_count) if with_count)
          )
        end
      end

      # The full history only: the delta of a snapshot keeps the read of the filter's own store.
      def recurring_sum(store, watermark:)
        rows = recurring_rows_for(store, watermark)

        BaseStore::RecurringAggregationResult.new(
          value: rows.sum(BigDecimal(0), &:value),
          snapshot_value: rows.sum(BigDecimal(0), &:snapshot_value),
          events_count: rows.sum(0, &:events_count),
          snapshot_events_count: rows.sum(0, &:snapshot_events_count)
        )
      end

      def grouped_recurring_sum(store, watermark:)
        group_rows(store, recurring_rows_for(store, watermark)).map do |groups, rows|
          BaseStore::GroupedRecurringAggregationResult.new(
            groups:,
            value: rows.sum(BigDecimal(0), &:value),
            snapshot_value: rows.sum(BigDecimal(0), &:snapshot_value),
            events_count: rows.sum(0, &:events_count),
            snapshot_events_count: rows.sum(0, &:snapshot_events_count)
          )
        end
      end

      # Mirrors ClickhouseStore#max, which answers 0 without a value.
      def max(store, with_count: true)
        row = self.class.combine(aggregation_type, {}, rows_for(store))

        BaseStore::AggregationResult.new(value: row.value || 0, events_count: (row.events_count if with_count))
      end

      def grouped_max(store, with_count: true)
        grouped_rows(store, with_count:)
      end

      # Mirrors ClickhouseStore#last, which keeps a missing value nil.
      def last(store, with_count: true)
        row = self.class.combine(aggregation_type, {}, rows_for(store))

        BaseStore::AggregationResult.new(value: row.value, events_count: (row.events_count if with_count))
      end

      def grouped_last(store, with_count: true)
        grouped_rows(store, with_count:)
      end

      private

      attr_reader :charge, :filter_keys, :incremental, :pregrouped

      def aggregation_type
        charge.billable_metric.aggregation_type
      end

      def grouped_rows(store, with_count: true)
        grouped_rows_for(store).map do |groups, rows|
          row = self.class.combine(aggregation_type, groups, rows)

          BaseStore::GroupedAggregationResult.new(
            groups:,
            value: row.value,
            events_count: (row.events_count if with_count)
          )
        end
      end

      def filter_key(charge_filter_id)
        charge_filter_id || DEFAULT_FILTER_KEY
      end

      def same_conditions?(store)
        key = filter_key(store.charge_filter_id)
        return false unless batch_index.key?(key)

        bucket = bucket(key)

        bucket.matching_filters == store.matching_filters && bucket.ignored_filters == store.ignored_filters
      end

      # The pricing buckets Fees::ChargeService computes the charge fees for, keyed by filter, down
      # to the ones to aggregate. The conditions of those still ignore the events of every filter
      # they rank behind, aggregated or not.
      #
      # They keep the charge's order whatever order the filters to aggregate come in: the
      # pre-filter answers them in no set order, and the batches, which the incremental cache keeps
      # rows for, have to be the same from one computation to the next.
      def pricing_buckets
        @pricing_buckets ||= begin
          buckets = Fees::ChargeService::Sources::Charge.new(charge:, boundaries: nil)
            .pricing_buckets
            .index_by { filter_key(it.charge_filter&.id) }

          filter_keys ? buckets.select { |key, _| filter_keys.include?(key) } : buckets # rubocop:disable Style/HashSlice -- slice would take the order of filter_keys
        end
      end

      def batch_index
        @batch_index ||= pricing_buckets.keys.each_slice(filters_per_scan).with_index.each_with_object({}) do |(keys, index), acc|
          keys.each { acc[it] = index }
        end
      end

      def batch_keys(index)
        pricing_buckets.keys.slice(index * filters_per_scan, filters_per_scan)
      end

      def filters_per_scan
        pregrouped ? FILTERS_PER_PREGROUPED_SCAN : FILTERS_PER_SCAN
      end

      # What decides which events each filter of the batch keeps, as the scan reads it.
      def batch_conditions(index)
        batch_keys(index).map do |key|
          bucket = bucket(key)

          [key, bucket.matching_filters, bucket.ignored_filters]
        end
      end

      # The conditions Fees::ChargeService gives the filter's store. Resolved per filter, as a
      # charge holding thousands of filters only reads the batches of those it aggregates.
      #
      # A charge without filters has no conditions, as its store has none.
      def bucket(key)
        @buckets[key] ||= if charge.filters.empty?
          Bucket.new(key:, matching_filters: {}, ignored_filters: [])
        else
          matching_and_ignored = pricing_buckets.fetch(key).matching_and_ignored_filters

          Bucket.new(
            key:,
            matching_filters: matching_and_ignored.matching_filters,
            ignored_filters: matching_and_ignored.ignored_filters
          )
        end
      end

      def group_keys
        @group_keys ||= pricing_buckets.values.flat_map(&:pricing_group_keys).uniq
      end

      def rows_for(store)
        key = filter_key(store.charge_filter_id)

        scan(store, batch_index.fetch(key)).fetch(key, [])
      end

      def grouped_rows_for(store)
        group_rows(store, rows_for(store))
      end

      def group_rows(store, rows)
        columns = store.grouped_by

        rows
          .group_by { |row| columns.index_with { row.groups[it].presence } }
          .to_a
      end

      # Read apart from the other rows: only an invoice persisting a snapshot asks for them, and it
      # never keeps rows between computations.
      def recurring_rows_for(store, watermark)
        key = filter_key(store.charge_filter_id)
        batch = batch_index.fetch(key)
        to_datetime = store.applicable_to_datetime

        @rows[[:recurring, batch, to_datetime, watermark]] ||=
          read_recurring_rows(store, batch, to_datetime:, watermark:)

        @rows[[:recurring, batch, to_datetime, watermark]].fetch(key, [])
      end

      # Asked by every recurring read the buckets serve (see UsageBucketStore#recurring_fallback_reason): one read
      # per batch instead of two per filter.
      def late_filter_keys(store, period)
        batch = batch_index.fetch(filter_key(store.charge_filter_id))

        @rows[[:late, batch, store.applicable_to_datetime, period]] ||= read_late_filter_keys(store, batch, period)
      end

      # The late events are those ClickhouseStore#late_ingestion? reads, attributed to the filters of the batch.
      # The re-send lookup does not depend on the filters: only the first batch read for the period runs it, and
      # without late events it reads no granule of events_raw.
      def read_late_filter_keys(store, batch, period)
        resent_key = [store.applicable_to_datetime, period]
        resent_sql = @resent.key?(resent_key) ? "0" : "(SELECT count() FROM (#{store.resent_after_watermark_sql(period)}))"

        sql = <<~SQL
          SELECT groupUniqArrayArray(#{filter_positions_sql(store, batch)}), #{resent_sql}
          FROM (#{store.late_events_sql(period, deduplicated_columns: [])}) AS events_enriched
        SQL

        positions, resent = Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          connection.select_rows(sql).first
        end

        @resent[resent_key] = resent.to_i.positive? unless @resent.key?(resent_key)
        positions.to_set { batch_keys(batch).fetch(it.to_i - 1) }
      end

      # One read per batch and window: the stores of the batch share it, and recurring metrics
      # read theirs without the lower boundary.
      def scan(store, batch)
        from_datetime = (store.from_datetime if store.use_from_boundary)
        to_datetime = store.applicable_to_datetime
        key = [batch, from_datetime, to_datetime]

        @rows[key] ||= if incremental
          incremental.rows(
            store:,
            from_datetime:,
            to_datetime:,
            conditions: batch_conditions(batch),
            group_keys:
          ) { |**window| read_rows(store, batch, **window) }
        else
          read_rows(store, batch, from_datetime:, to_datetime:)
        end
      end

      # The rows of the batch's filters for the events of `from_datetime` (included) to
      # `to_datetime` (included) or `before` (excluded).
      def read_rows(store, batch, from_datetime:, to_datetime:, before: nil)
        sql = scan_sql(store, batch:, from_datetime:, to_datetime:, before:)

        select_rows(sql, batch) do |groups, (value, events_count, timestamp)|
          Row.new(groups:, value: row_value(value), events_count: events_count.to_i, timestamp: timestamp&.to_i)
        end
      end

      # A recurring metric reads its whole history, up to `to_datetime` (included).
      def read_recurring_rows(store, batch, to_datetime:, watermark:)
        sql = scan_sql(store, batch:, from_datetime: nil, to_datetime:, watermark:)

        select_rows(sql, batch) do |groups, (value, snapshot_value, events_count, snapshot_events_count)|
          RecurringRow.new(
            groups:,
            value: row_value(value),
            snapshot_value: row_value(snapshot_value),
            events_count: events_count.to_i,
            snapshot_events_count: snapshot_events_count.to_i
          )
        end
      end

      def select_rows(sql, batch)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          connection.select_all(sql).rows.each_with_object({}) do |(position, *columns), acc|
            filter_key = batch_keys(batch).fetch(position.to_i - 1)
            groups = group_keys.zip(columns.first(group_keys.size)).to_h

            (acc[filter_key] ||= []) << yield(groups, columns.drop(group_keys.size))
          end
        end
      end

      # A sum without values is 0, as in the filter stores, while a max or a latest value stays nil.
      def row_value(value)
        if value.nil?
          (aggregation_type == "max_agg" || aggregation_type == "latest_agg") ? nil : BigDecimal(0)
        else
          BigDecimal(value.to_s)
        end
      end

      # With a `watermark`, the rows are those of a recurring sum (see #recurring_sum).
      def scan_sql(store, batch:, from_datetime:, to_datetime:, before: nil, watermark: nil)
        columns = %w[decimal_value properties]
        columns << "enriched_at" if watermark

        events_sql = store.deduplicated_events_sql(from_datetime:, to_datetime:, deduplicated_columns: columns, before:)

        group_columns = group_keys.map.with_index do |key, index|
          "#{store.sanitized_property_name(key)} AS g_#{index}"
        end
        group_names = Array.new(group_keys.size) { "g_#{it}" }
        aggregates = watermark ? recurring_aggregates_sql(watermark) : aggregates_sql

        if pregroup?(batch)
          events_sql = pregrouped_events_sql(store, batch, events_sql:, aggregates:)
          aggregates = Array.new(aggregates.size) { "sum(events_enriched.a_#{it})" }
        end

        <<~SQL.squish
          SELECT
            #{["filter_position", *group_columns, *aggregates].join(", ")}
          FROM (#{events_sql}) AS events_enriched
          ARRAY JOIN #{filter_positions_sql(store, batch)} AS filter_position
          GROUP BY #{["filter_position", *group_names].join(", ")}
        SQL
      end

      # The events aggregated by the properties the batch reads, with these properties only, so that
      # the filters are attributed once per combination: a subscription sends millions of events
      # but few distinct combinations of them. A property an event does not have reads back as an
      # empty string, as it does from the event.
      def pregrouped_events_sql(store, batch, events_sql:, aggregates:)
        keys = property_keys(batch)
        columns = keys.map.with_index { |key, index| "#{store.sanitized_property_name(key)} AS p_#{index}" }
        names = Array.new(keys.size) { "p_#{it}" }
        properties = keys.zip(names).map { |key, name| "#{sanitize_clickhouse_sql(["?", key])}, #{name}" }

        <<~SQL
          SELECT map(#{properties.join(", ")}) AS properties, #{Array.new(aggregates.size) { "a_#{it}" }.join(", ")}
          FROM (
            SELECT #{[*columns, *aggregates.map.with_index { |sql, index| "#{sql} AS a_#{index}" }].join(", ")}
            FROM (#{events_sql}) AS events_enriched
            GROUP BY #{names.join(", ")}
          )
        SQL
      end

      # A filter ignored in parts of the window only is told apart by the timestamp of the events,
      # which their grouping loses: its batch attributes every event.
      def pregroup?(batch)
        pregrouped && property_keys(batch).any? && batch_keys(batch).none? do |key|
          bucket(key).ignored_filters.any? { BillingPeriodFilters::IgnoredFilter.split(it).last }
        end
      end

      def property_keys(batch)
        filters = batch_keys(batch).flat_map do |key|
          bucket = bucket(key)

          [bucket.matching_filters, *bucket.ignored_filters.map { BillingPeriodFilters::IgnoredFilter.split(it).first }]
        end

        (filters.flat_map(&:keys) + group_keys).map(&:to_s).uniq
      end

      # The value, the events count and, for the latest value, its timestamp. The value is wrapped
      # in a tuple for argMax, which would otherwise skip the events without one rather than
      # answer nil for a latest event without a value, as ClickhouseStore#last does.
      def aggregates_sql
        case aggregation_type
        when "max_agg"
          ["max(events_enriched.decimal_value)", "count()"]
        when "latest_agg"
          [
            "tupleElement(argMax(tuple(events_enriched.decimal_value), events_enriched.timestamp), 1)",
            "count()",
            "toUnixTimestamp64Milli(max(events_enriched.timestamp))"
          ]
        else
          ["sum(#{wide_decimal_sql("events_enriched.decimal_value")})", "count()"]
        end
      end

      def recurring_aggregates_sql(watermark)
        ingested_before_watermark = ActiveRecord::Base.sanitize_sql_for_conditions(["events_enriched.enriched_at <= ?", watermark])

        [
          "sum(#{wide_decimal_sql("events_enriched.decimal_value")})",
          "sumIf(#{wide_decimal_sql("events_enriched.decimal_value")}, #{ingested_before_watermark})",
          "count()",
          "countIf(#{ingested_before_watermark})"
        ]
      end

      # The positions in the batch of the filters an event counts in. An event none of them keeps
      # is dropped by the ARRAY JOIN, as it is by each of their stores. Positions rather than the
      # filter ids: the array is built for every event, and a small integer per filter keeps it far
      # lighter than a copy of each id.
      def filter_positions_sql(store, batch)
        attributions = batch_keys(batch).map.with_index(1) do |key, position|
          bucket = bucket(key)
          condition = store.filters_condition_sql(
            matching_filters: bucket.matching_filters,
            ignored_filters: bucket.ignored_filters
          )

          "if(#{condition}, #{position}, 0)"
        end

        "arrayFilter(x -> x > 0, [#{attributions.join(", ")}])"
      end
    end
  end
end
