# frozen_string_literal: true

module RealtimeUsage
  # Aggregates the events of a subscription that its buckets cannot answer, for every charge they serve,
  # into rows shaped as FetchBucketsService's. The events are matched by code and by the charge's
  # current filters, so they count whatever subscription or charge the pipeline tied them to.
  #
  # Every event is attributed to the charge filters it meets, as in ChargeFiltersScan, with one query
  # per batch of filters rather than one per charge.
  class RawWindowsScan
    include Events::Stores::Utils::ClickhouseSqlHelpers

    FILTERS_PER_SCAN = Events::Stores::ChargeFiltersScan::FILTERS_PER_SCAN

    # Every query reads all the events of the windows. Past this many, the events store costs less: it
    # only reads the filters its pre-filter found usage for.
    MAX_SCANS = 5

    # `from` is included. The window ends before `before`, or at `to` included.
    Window = Data.define(:from, :before, :to) do
      def initialize(from:, before: nil, to: nil)
        super
      end
    end

    # One pricing bucket of a charge, the default filter having the empty id the buckets write.
    Target = Data.define(:charge, :charge_filter_id, :condition, :group_keys)

    def initialize(subscription:, charges:, windows:)
      @subscription = subscription
      @charges = charges
      @windows = windows
    end

    def too_large?
      pricing_buckets.sum { |_charge, buckets| buckets.size } > FILTERS_PER_SCAN * MAX_SCANS
    end

    def rows
      return [] if windows.empty? || targets.empty?

      targets.each_slice(FILTERS_PER_SCAN).flat_map { read_rows(it) }
    end

    private

    attr_reader :subscription, :charges, :windows

    def pricing_buckets
      @pricing_buckets ||= charges.map do |charge|
        [charge, Fees::ChargeService::Sources::Charge.new(charge:, boundaries: nil).pricing_buckets]
      end
    end

    def targets
      @targets ||= pricing_buckets.flat_map do |charge, buckets|
        buckets.map do |bucket|
          Target.new(
            charge:,
            charge_filter_id: bucket.charge_filter&.id || "",
            condition: target_condition(charge, bucket),
            group_keys: bucket.pricing_group_keys
          )
        end
      end
    end

    # A charge without filters keeps all the events of its code, as its store does.
    def target_condition(charge, bucket)
      code_condition = sql_condition("events_enriched.code = ?", charge.billable_metric.code)
      return code_condition if charge.filters.empty?

      filters = bucket.matching_and_ignored_filters
      condition = condition_store.filters_condition_sql(
        matching_filters: filters.matching_filters,
        ignored_filters: filters.ignored_filters
      )

      "#{code_condition} AND #{condition}"
    end

    def condition_store
      @condition_store ||= Events::Stores::ClickhouseStore.new(billing_context: nil, boundaries: nil)
    end

    def read_rows(batch)
      group_keys = batch.flat_map(&:group_keys).uniq

      Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
        connection.select_rows(scan_sql(batch, group_keys)).map do |position, *columns|
          target = batch.fetch(position.to_i - 1)
          groups = group_keys.zip(columns.first(group_keys.size)).to_h.transform_values(&:presence)

          build_row(target, groups, *columns.drop(group_keys.size))
        end
      end
    end

    def build_row(target, groups, events_count, sum, max, latest, last_event_ms, precise_total_amount_cents)
      aggregation_type = target.charge.billable_metric.aggregation_type.delete_suffix("_agg")
      units = case aggregation_type
      when "count" then events_count
      when "max" then max
      when "latest" then latest
      else sum
      end

      {
        charge_id: target.charge.id,
        charge_filter_id: target.charge_filter_id,
        groups: target.group_keys.index_with { groups[it] },
        aggregation_type:,
        units: BigDecimal((units || 0).to_s),
        last_event_at: Time.zone.at(Rational(last_event_ms.to_i, 1000)),
        events_count: events_count.to_i,
        precise_total_amount_cents: (aggregation_type == "sum") ? BigDecimal((precise_total_amount_cents || 0).to_s) : BigDecimal(0)
      }
    end

    def scan_sql(batch, group_keys)
      # A key only splits the rows of the targets grouping on it.
      group_columns = group_keys.map.with_index do |key, index|
        positions = batch.each_with_index.filter_map { |target, i| i + 1 if target.group_keys.include?(key) }

        "if(position IN (#{positions.join(", ")}), #{condition_store.sanitized_property_name(key)}, '') AS g_#{index}"
      end
      group_names = Array.new(group_keys.size) { "g_#{it}" }
      positions = batch.map.with_index(1) { |target, position| "if(#{target.condition}, #{position}, 0)" }

      # Not squished: the filter values and the external id are inlined, and their inner whitespace counts.
      <<~SQL
        SELECT
          #{["position", *group_columns].join(", ")},
          count(),
          sum(#{wide_decimal_sql("events_enriched.decimal_value")}),
          max(events_enriched.decimal_value),
          tupleElement(argMax(tuple(events_enriched.decimal_value), events_enriched.timestamp), 1),
          toUnixTimestamp64Milli(max(events_enriched.timestamp)),
          sum(events_enriched.precise_total_amount_cents)
        FROM (#{events_sql(batch)}) AS events_enriched
        ARRAY JOIN arrayFilter(x -> x > 0, [#{positions.join(", ")}]) AS position
        GROUP BY #{["position", *group_names].join(", ")}
      SQL
    end

    # Deduplicated with FINAL, as ClickhouseStore#deduplicated_events_sql.
    def events_sql(batch)
      columns = Events::Stores::ClickhouseStore::DEDUP_KEY_COLUMNS + %w[decimal_value properties precise_total_amount_cents]
      codes = batch.map { it.charge.billable_metric.code }.uniq

      <<~SQL
        SELECT #{columns.join(", ")}
        FROM events_enriched FINAL
        WHERE #{sql_condition(
          "organization_id = ? AND code IN (?) AND external_subscription_id = ?",
          subscription.organization_id, codes, subscription.external_id
        )}
          AND (#{windows.map { window_condition(it) }.join(" OR ")})
      SQL
    end

    def window_condition(window)
      upper = window.before ? sql_condition("timestamp < ?", window.before) : sql_condition("timestamp <= ?", window.to)

      "(#{sql_condition("timestamp >= ?", window.from)} AND #{upper})"
    end
  end
end
