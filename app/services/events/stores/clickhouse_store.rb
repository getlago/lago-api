# frozen_string_literal: true

module Events
  module Stores
    class ClickhouseStore < BaseStore
      include Events::Stores::Utils::QueryHelpers
      include Events::Stores::Utils::ClickhouseSqlHelpers

      # Give ClickHouse time to consume and merge the `events_enriched` event
      # processed on the events processor side
      CLICKHOUSE_MERGE_DELAY = 15.seconds

      DEDUP_KEY_COLUMNS = %w[code organization_id external_subscription_id transaction_id timestamp].freeze
      # ClickHouse escapes quotes and backslashes in strings: 'a\\b''c'
      SQL_STRING_LITERAL = /'(?:[^'\\]|\\.|'')*'/

      def events(force_from: false, ordered: false)
        Events::Stores::Utils::ClickhouseConnection.with_retry do
          events_from = (from_datetime if force_from || use_from_boundary)
          events_to = (applicable_to_datetime if applicable_to_datetime)

          deduplicated_subquery = deduplicated_events_sql(
            from_datetime: events_from,
            to_datetime: events_to,
            deduplicated_columns: %w[value decimal_value properties precise_total_amount_cents]
          )

          scope = events_model.from("(#{deduplicated_subquery}) AS events_enriched")
          # The product model selects its own table name, which the alias hides.
          scope = scope.select("events_enriched.*") if product_events?
          scope = scope.order(timestamp: :asc) if ordered
          scope = apply_grouped_by_values(scope) if grouped_by_values?
          filters_scope(scope)
        end
      end

      def events_cte_queries(force_from: false, ordered: false, select: arel_table[Arel.star], deduplicated_columns: [])
        # Ensure presence of one of value or decimal_value for the ordering
        order_column = deduplicated_columns.include?("decimal_value") ? "decimal_value" : "value"
        deduplicated_columns << order_column if ordered

        events_from = (from_datetime if force_from || use_from_boundary)
        events_to = (applicable_to_datetime if applicable_to_datetime)

        query = arel_table
        query = query.order(arel_table[:timestamp].desc, arel_table[order_column]) if ordered

        query = apply_arel_grouped_by_values(query) if grouped_by_values?
        query = arel_filters_scope(query)

        {
          "events_enriched" => deduplicated_events_sql(from_datetime: events_from, to_datetime: events_to, deduplicated_columns:),
          "events" => query.project(select).to_sql(::Clickhouse::EventsEnriched)
        }
      end

      # ClickHouse cannot guarantee that events_enriched will be deduplicated all the time,
      # so we deduplicate at query time with the `FINAL` modifier: the ReplacingMergeTree
      # engine collapses the rows sharing the same sorting key at read time, keeping the
      # row from the most recent part (the latest enrichment).
      # This replaces a previous two-pass implementation (`GROUP BY` the dedup key +
      # `INNER ANY JOIN`) which was dominating the ClickHouse cluster CPU, and an even
      # earlier `argMax` version which caused ClickHouse OOM on large subscriptions.
      # `before` excludes its own timestamp, unlike `to_datetime`: a window cut in two at the same
      # instant counts each event once (see ChargeFiltersScan::IncrementalCache).
      def deduplicated_events_sql(from_datetime:, to_datetime:, deduplicated_columns: [], before: nil)
        columns = deduplicated_columns.dup

        # Grouping and filtering is made based on the properties
        if grouped_by.present? || grouped_by_values? || matching_filters.present? || ignored_filters.present?
          columns << "properties"
        end

        selected_columns = (dedup_key_columns + columns).uniq.join(", ")

        <<~SQL.squish
          SELECT #{selected_columns}
          FROM #{events_table} FINAL
          WHERE #{deduplicated_events_where_sql(from_datetime:, to_datetime:, before:)}
        SQL
      end

      def deduplicated_events_where_sql(from_datetime:, to_datetime:, before: nil)
        conditions = [
          sanitize_clickhouse_sql(
            [
              "organization_id = ? AND code = ? AND #{scope_column} = ?",
              billing_context.organization_id,
              code,
              billing_context.external_id
            ]
          )
        ]

        conditions << sanitize_clickhouse_sql(["timestamp >= ?", from_datetime]) if from_datetime
        conditions << upper_timestamp_boundary_sql(to_datetime) if to_datetime
        conditions << sanitize_clickhouse_sql(["timestamp < ?", before]) if before
        conditions.join(" AND ")
      end

      # Returns the distinct [code, properties, last_seen_at] combinations present in the events
      # of the period. Only properties present in the filter_keys are considered, so the result
      # holds only the dimensions that can be matched against charge filters.
      # An empty hash represents the default (no filter) bucket.
      # last_seen_at is the enriched_at of the most recent event in the combination. With
      # with_last_seen_at disabled the aggregate is not computed and last_seen_at is nil, which
      # callers that never read it use to avoid scanning the column (see BillingPeriodFilterService).
      #
      # ClickHouse stores properties as a Map(String, String); a missing key reads back as an
      # empty string, so blank values are dropped to mirror the Postgres jsonb behaviour.
      def distinct_codes_and_property_combinations(codes:, filter_keys:, include_all_history: false, with_last_seen_at: true, ingested_after: nil)
        return [] if codes.empty?

        Events::Stores::Utils::ClickhouseConnection.with_retry do
          scope = ::Clickhouse::EventsEnriched
            .from("#{events_table} AS events_enriched")
            .where(scope_column => billing_context.external_id)
            .where(organization_id: billing_context.organization_id)
            .where(code: codes)
            .where("events_enriched.timestamp <= ?", applicable_to_datetime)
          scope = scope.where("events_enriched.timestamp >= ?", from_datetime) unless include_all_history
          # Only the properties of the rows passing this condition are read, which is what makes an
          # incremental read cheap: the properties map is most of the bytes of a row.
          scope = scope.where("events_enriched.enriched_at > ?", ingested_after) if ingested_after

          selects = ["code AS code"]
          group_columns = ["code"]
          filter_keys.each_with_index do |key, index|
            selects << sanitize_clickhouse_sql(["properties[?] AS prop_#{index}", key.to_s])
            group_columns << "prop_#{index}"
          end
          selects << (with_last_seen_at ? "MAX(enriched_at) AS last_seen_at" : "NULL AS last_seen_at")

          scope.select(selects.join(", ")).group(group_columns.join(", ")).map do |row|
            combination = {}
            filter_keys.each_with_index do |key, index|
              value = row.read_attribute("prop_#{index}")
              combination[key] = value if value.present?
            end

            [row.code, combination, row.read_attribute("last_seen_at")]
          end
        end
      end

      def events_values(limit: nil, force_from: false, exclude_event: false)
        Events::Stores::Utils::ClickhouseConnection.with_retry do
          scope = events(force_from:, ordered: true)

          scope = scope.where("events_enriched.transaction_id != ?", filters[:event].transaction_id) if exclude_event
          scope = scope.limit(limit) if limit

          scope.pluck("events_enriched.decimal_value")
        end
      end

      def last_event
        Events::Stores::Utils::ClickhouseConnection.with_retry { events(ordered: true).last }
      end

      def grouped_last_event
        groups, group_names = grouped_arel_columns

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: groups + [arel_table[:decimal_value].as("property"), arel_table[:timestamp]],
            deduplicated_columns: %w[decimal_value]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              DISTINCT ON (#{group_names}) #{group_names},
              events.timestamp,
              property
            FROM events
            ORDER BY #{group_names}, events.timestamp DESC
          SQL

          prepare_grouped_result(connection.select_all(sql).rows, timestamp: true)
        end
      end

      def prorated_events_values(total_duration)
        ratio_sql = duration_ratio_sql(
          "events_enriched.timestamp", to_datetime, total_duration, timezone
        )

        Events::Stores::Utils::ClickhouseConnection.with_retry do
          events(ordered: true).pluck(Arel.sql("events_enriched.decimal_value * (#{ratio_sql})"))
        end
      end

      def weighted_events_values
        Events::Stores::Utils::ClickhouseConnection.with_retry do
          # Match the whole-second duration used by weighted_sum.
          seconds = sql_condition("date_diff('seconds', events_enriched.timestamp, toDateTime64(?, 5, 'UTC'))", to_datetime.ceil)
          scope = events(force_from: true, ordered: true)
            .where("events_enriched.decimal_value IS NOT NULL")
            .order(Arel.sql("events_enriched.transaction_id"))

          scope.pluck(Arel.sql("#{wide_decimal_value} * #{seconds} / #{charges_duration.days.to_i}")).map { |value| BigDecimal(value) }
        end
      end

      def count
        value = Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          connection.select_value(count_query).to_i
        end

        build_aggregation_result_from_value(value)
      end

      # Counting deduplicated events only needs the number of distinct dedup keys,
      # so we count directly on the deduplicated table without materializing any
      # other column.
      #
      # When the count is filtered (grouped_by_values or matching/ignored filters)
      # we keep the CTE-based path so the filter still applies to the deduplicated
      # rows (identical semantics).
      def count_query
        filtered = grouped_by_values? || matching_filters.present? || ignored_filters.present?

        if filtered
          return with_ctes(events_cte_queries(deduplicated_columns: %w[value]), <<-SQL)
            SELECT count()
            FROM events
          SQL
        end

        events_from = (from_datetime if use_from_boundary)

        <<~SQL.squish
          SELECT count()
          FROM #{events_table} FINAL
          WHERE #{deduplicated_events_where_sql(from_datetime: events_from, to_datetime: applicable_to_datetime)}
        SQL
      end

      def grouped_count(columns = grouped_by)
        groups, column_names = grouped_arel_columns(columns)

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: groups + [arel_table[:transaction_id]],
            deduplicated_columns: %w[value properties]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              #{column_names},
              toDecimal32(count(), 0)
            FROM events
            GROUP BY #{column_names}
          SQL

          grouped_results_with_value_as_count(prepare_grouped_result(connection.select_all(sql).rows, columns: columns))
        end
      end

      # NOTE: check if an event created before the current on belongs to an active (as in present and not removed)
      #       unique property
      def active_unique_property?(event)
        previous_event = Events::Stores::Utils::ClickhouseConnection.with_retry do
          query = events
            .where("events_enriched.properties[?] = ?", aggregation_property, event.properties[aggregation_property]&.to_s)

          if event.persisted? && event.transaction_id.present?
            query
              .where(
                "events_enriched.timestamp < ? OR (events_enriched.timestamp = ? AND events_enriched.transaction_id < ?)",
                event.timestamp,
                event.timestamp,
                event.transaction_id
              )
              .order(timestamp: :desc, transaction_id: :desc)
          else
            query
              .where("events_enriched.timestamp < ?", event.timestamp)
              .order(timestamp: :desc)
          end.first
        end

        previous_event && (
          previous_event.properties["operation_type"].nil? ||
          previous_event.properties["operation_type"] == "add"
        )
      end

      def unique_count
        result = Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Events::Stores::Clickhouse::UniqueCountQuery.new(store: self)
          sql = sanitize_clickhouse_sql(
            [
              sanitize_colon(query.query),
              {decimal_date_scale: DECIMAL_DATE_SCALE}
            ]
          )
          connection.select_one(sql)
        end

        build_aggregation_result_from_value(result["aggregation"])
      end

      # NOTE: not used in production, only for debug purpose to check the computed values before aggregation
      def unique_count_breakdown
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Events::Stores::Clickhouse::UniqueCountQuery.new(store: self)

          connection.select_all(
            sanitize_clickhouse_sql(
              [
                sanitize_colon(query.breakdown_query),
                {decimal_date_scale: DECIMAL_DATE_SCALE}
              ]
            )
          ).rows
        end
      end

      def prorated_unique_count
        result = Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Events::Stores::Clickhouse::UniqueCountQuery.new(store: self)
          sql = sanitize_clickhouse_sql(
            [
              sanitize_colon(query.prorated_query),
              {
                from_datetime:,
                to_datetime:,
                decimal_date_scale: DECIMAL_DATE_SCALE,
                timezone: customer.applicable_timezone
              }
            ]
          )
          connection.select_one(sql)
        end

        build_aggregation_result_from_value(result["aggregation"])
      end

      def prorated_unique_count_breakdown(with_remove: false)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Events::Stores::Clickhouse::UniqueCountQuery.new(store: self)
          sql = sanitize_clickhouse_sql(
            [
              sanitize_colon(query.prorated_breakdown_query(with_remove:)),
              {
                from_datetime:,
                to_datetime:,
                decimal_date_scale: DECIMAL_DATE_SCALE,
                timezone: customer.applicable_timezone
              }
            ]
          )

          connection.select_all(sql).to_a
        end
      end

      def grouped_unique_count(columns = grouped_by)
        duplicated_unique_count_store = dup
        duplicated_unique_count_store.grouped_by = columns

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Events::Stores::Clickhouse::UniqueCountQuery.new(store: duplicated_unique_count_store)
          sql = sanitize_clickhouse_sql(
            [
              sanitize_colon(query.grouped_query),
              {
                to_datetime:,
                decimal_date_scale: DECIMAL_DATE_SCALE
              }
            ]
          )

          grouped_results_with_value_as_count(
            prepare_grouped_result(connection.select_all(sql).rows, columns: columns)
          )
        end
      end

      def grouped_prorated_unique_count
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Events::Stores::Clickhouse::UniqueCountQuery.new(store: self)
          sql = sanitize_clickhouse_sql(
            [
              sanitize_colon(query.grouped_prorated_query),
              {
                from_datetime:,
                to_datetime:,
                decimal_date_scale: DECIMAL_DATE_SCALE,
                timezone: customer.applicable_timezone
              }
            ]
          )
          grouped_results_with_value_as_count(
            prepare_grouped_result(connection.select_all(sql).rows)
          )
        end
      end

      def max(with_count: true)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          sql = with_ctes(events_cte_queries(deduplicated_columns: %w[decimal_value]), <<-SQL)
            SELECT
              max(events.decimal_value) as value,
              #{with_count ? "count()" : "null"} as events_count
            FROM events
          SQL

          build_aggregation_result(connection.select_one(sql))
        end
      end

      def grouped_max(columns = grouped_by, with_count: true)
        groups, column_names = grouped_arel_columns(columns)

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: groups + [arel_table[:decimal_value].as("property"), arel_table[:timestamp]],
            deduplicated_columns: %w[decimal_value properties]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              #{column_names},
              MAX(property),
              #{with_count ? "count()" : "null"}
            FROM events
            GROUP BY #{column_names}
          SQL

          prepare_grouped_aggregated_values(connection.select_all(sql).rows, columns: columns)
        end
      end

      def last(with_count: true)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: [arel_table[:decimal_value].as("property"), arel_table[:timestamp]],
            deduplicated_columns: %w[decimal_value properties]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              property as value,
              #{with_count ? "count() OVER ()" : "null"} as events_count
            FROM events
            ORDER BY events.timestamp DESC
            LIMIT 1
          SQL

          build_last_aggregation_result(connection.select_one(sql), with_count:)
        end
      end

      def grouped_last(columns = grouped_by, with_count: true)
        groups, column_names = grouped_arel_columns(columns)
        distinct_on_names = grouped_by.present? ? grouped_arel_columns.last : nil

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: groups + [arel_table[:decimal_value].as("property"), arel_table[:timestamp]],
            deduplicated_columns: %w[decimal_value properties]
          )

          sql = if distinct_on_names
            count_select = with_count ? "count() OVER (PARTITION BY #{distinct_on_names})" : "null"
            with_ctes(ctes_sql, <<-SQL)
              SELECT
                DISTINCT ON (#{distinct_on_names}) #{column_names},
                property,
                #{count_select} as events_count
              FROM events
              ORDER BY #{distinct_on_names}, events.timestamp DESC
            SQL
          else
            count_select = with_count ? "count() OVER ()" : "null"
            with_ctes(ctes_sql, <<-SQL)
              SELECT
                #{column_names},
                property,
                #{count_select} as events_count
              FROM events
              ORDER BY events.timestamp DESC
              LIMIT 1
            SQL
          end

          prepare_grouped_aggregated_values(connection.select_all(sql).rows, columns: columns)
        end
      end

      def sum_precise_total_amount_cents
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          sql = with_ctes(events_cte_queries(deduplicated_columns: %w[precise_total_amount_cents]), <<-SQL)
            SELECT COALESCE(SUM(events.precise_total_amount_cents), 0)
            FROM events
          SQL

          BigDecimal(connection.select_value(sql).presence || 0)
        end
      end

      def grouped_sum_precise_total_amount_cents
        groups, group_names = grouped_arel_columns

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: groups + [arel_table[:precise_total_amount_cents].as("precise_total_amount_cents")],
            deduplicated_columns: %w[precise_total_amount_cents]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              #{group_names},
              sum(events.precise_total_amount_cents)
            FROM events
            GROUP BY #{group_names}
          SQL

          prepare_grouped_result(connection.select_all(sql).rows, decimal: true)
        end
      end

      def sum(with_count: true)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          sql = with_ctes(events_cte_queries(deduplicated_columns: %w[decimal_value]), <<-SQL)
            SELECT
              sum(#{wide_decimal_sql("events.decimal_value")}) as value,
              #{with_count ? "count()" : "null"} as events_count
            FROM events
          SQL

          build_aggregation_result(connection.select_one(sql))
        end
      end

      def grouped_sum(columns = grouped_by, with_count: true)
        groups, column_names = grouped_arel_columns(columns)

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: groups + [arel_table[:decimal_value].as("property")],
            deduplicated_columns: %w[decimal_value properties]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              #{column_names},
              sum(#{wide_decimal_sql("events.property")}),
              #{with_count ? "count()" : "null"}
            FROM events
            GROUP BY #{column_names}
          SQL

          prepare_grouped_aggregated_values(connection.select_all(sql).rows, columns: columns)
        end
      end

      def recurring_sum(watermark:, period: nil)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = recurring_events_cte_queries(
            period,
            select: [arel_table[:decimal_value].as("property"), arel_table[:enriched_at]],
            deduplicated_columns: %w[decimal_value]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT #{recurring_sum_sql(watermark)}
            FROM events
          SQL

          build_recurring_aggregation_result(connection.select_one(sql))
        end
      end

      def late_ingestion?(period)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = arel_table
          query = apply_arel_grouped_by_values(query) if grouped_by_values?
          query = arel_filters_scope(query)

          sql = with_ctes(
            {"events_enriched" => late_events_sql(period, deduplicated_columns: [])},
            "#{query.project(Arel.sql("1")).to_sql(::Clickhouse::EventsEnriched)} LIMIT 1"
          )

          connection.select_value(sql).present?
        end
      end

      # The first copy is read from events_raw, which keeps every insert: events_enriched can have merged it away.
      # A single insert ingested by the watermark but enriched after it is a late event, not a re-send.
      # The late copies are not filtered: a re-send can move an event out of the bucket whose snapshot holds it.
      def resent_after_watermark?(period)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          connection.select_value(resent_after_watermark_sql(period)).present?
        end
      end

      # One row when a late copy re-sends an event, none otherwise.
      # `events_raw.ingested_at` is a `DateTime` on some deployments: it rejects a watermark string with milliseconds,
      # which `toDateTime64` parses before the comparison.
      def resent_after_watermark_sql(period)
        <<~SQL
          SELECT 1
          FROM #{raw_events_table}
          WHERE #{deduplicated_events_where_sql(from_datetime: nil, to_datetime: period.to_datetime)}
            AND (transaction_id, timestamp) IN (
              SELECT transaction_id, timestamp FROM (#{late_events_sql(period, deduplicated_columns: [])})
            )
          GROUP BY transaction_id, timestamp
          HAVING count() > 1 AND #{sql_condition("countIf(ingested_at <= toDateTime64(?, 3, 'UTC')) > 0", period.watermark)}
          LIMIT 1
        SQL
      end

      def grouped_recurring_sum(watermark:, period: nil)
        groups, column_names = grouped_arel_columns

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = recurring_events_cte_queries(
            period,
            select: groups + [arel_table[:decimal_value].as("property"), arel_table[:enriched_at]],
            deduplicated_columns: %w[decimal_value properties]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT #{column_names}, #{recurring_sum_sql(watermark)}
            FROM events
            GROUP BY #{column_names}
          SQL

          prepare_grouped_recurring_values(connection.select_all(sql).rows)
        end
      end

      def prorated_sum(period_duration:, persisted_duration: nil)
        ratio = if persisted_duration
          persisted_duration.fdiv(period_duration)
        else
          duration_ratio_sql(
            "events_enriched.timestamp", to_datetime, period_duration, timezone
          )
        end

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: [
              arel_table[:decimal_value],
              prorated_decimal_value(ratio).as("prorated_value")
            ],
            deduplicated_columns: %w[decimal_value]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              sum(events.prorated_value) as prorated_value,
              sum(#{wide_decimal_sql("events.decimal_value")}) as value,
              count() as events_count
            FROM events
          SQL

          build_prorated_aggregation_result(connection.select_one(sql))
        end
      end

      def grouped_prorated_sum(period_duration:, persisted_duration: nil)
        groups, group_names = grouped_arel_columns

        ratio = if persisted_duration
          persisted_duration.fdiv(period_duration)
        else
          duration_ratio_sql("events_enriched.timestamp", to_datetime, period_duration, timezone)
        end

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: groups + [
              arel_table[:decimal_value],
              prorated_decimal_value(ratio).as("prorated_value")
            ],
            deduplicated_columns: %w[decimal_value]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              #{group_names},
              sum(events.prorated_value) as prorated_value,
              sum(#{wide_decimal_sql("events.decimal_value")}) as value,
              count() as events_count
            FROM events
            GROUP BY #{group_names}
          SQL

          prepare_grouped_prorated_result(connection.select_all(sql).rows)
        end
      end

      def sum_date_breakdown
        date_field = date_in_customer_timezone_sql("events_enriched.timestamp", timezone)

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          ctes_sql = events_cte_queries(
            select: [
              Arel::Nodes::NamedFunction.new(
                "toDate",
                [Arel::Nodes::SqlLiteral.new(date_field)]
              ).as("day"),
              arel_table[:decimal_value].as("property")
            ],
            deduplicated_columns: %w[decimal_value]
          )

          sql = with_ctes(ctes_sql, <<-SQL)
            SELECT
              events.day,
              sum(#{wide_decimal_sql("events.property")}) AS day_sum
            FROM events
            GROUP BY events.day
            ORDER BY events.day asc
          SQL

          connection.select_all(Arel.sql(sql)).rows.map do |row|
            {date: row.first.to_date, value: row.last}
          end
        end
      end

      def weighted_sum(initial_value: 0)
        result = Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Events::Stores::Clickhouse::WeightedSumQuery.new(store: self)

          sql = sanitize_clickhouse_sql(
            [
              sanitize_colon(query.query),
              {
                from_datetime:,
                to_datetime: to_datetime.ceil,
                initial_value: decimal_literal(initial_value || 0)
              }
            ]
          )

          connection.select_one(sql)
        end

        build_weighted_aggregation_result(
          value: BigDecimal(result["aggregation"].presence || 0),
          variation_with_initial: BigDecimal(result["variation_with_initial"].presence || 0),
          rows_count: result["rows_count"].to_i,
          initial_value:
        )
      end

      def weighted_opening_units(initial_value:)
        return BigDecimal(0) if initial_value.to_d.zero?

        # ClickHouse date_diff counts whole-second boundaries, even when the start is fractional.
        seconds = to_datetime.ceil.to_i - from_datetime.to_i
        initial_value.to_d * seconds / charges_duration.days.to_i
      end

      def grouped_weighted_sum(columns = grouped_by, initial_value: 0, initial_values: [])
        duplicated_weighted_sum_store = dup
        duplicated_weighted_sum_store.grouped_by = columns

        baseline_initial_values = if initial_values.present?
          initial_values
        elsif initial_value.to_d.nonzero?
          [{groups: {}, value: initial_value}]
        else
          []
        end

        formatted_initial_values = duplicated_weighted_sum_store.formatted_weighted_sum_initial_values(baseline_initial_values)
        return [] if formatted_initial_values.empty?

        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Clickhouse::WeightedSumQuery.new(store: duplicated_weighted_sum_store)

          sql = sanitize_clickhouse_sql(
            [
              sanitize_colon(query.grouped_query(initial_values: formatted_initial_values)),
              {
                from_datetime:,
                to_datetime: to_datetime.ceil
              }
            ]
          )

          prepare_grouped_weighted_values(connection.select_all(sql).rows, formatted_initial_values, columns: columns)
        end
      end

      # NOTE: not used in production, only for debug purpose to check the computed values before aggregation
      def weighted_sum_breakdown(initial_value: 0)
        Events::Stores::Utils::ClickhouseConnection.connection_with_retry do |connection|
          query = Events::Stores::Clickhouse::WeightedSumQuery.new(store: self)

          rows = connection.select_all(
            sanitize_clickhouse_sql(
              [
                sanitize_colon(query.breakdown_query),
                {
                  from_datetime:,
                  to_datetime: to_datetime.ceil,
                  initial_value: decimal_literal(initial_value || 0)
                }
              ]
            )
          ).rows
          # `date_diff` actually returns an `Int64` and ActiveRecord transform that into a `String`. If we cast the
          # result in a `Int32`, then we get the result as `Integer`:
          # ```ruby
          # lago-api(staging)> Clickhouse::BaseRecord.connection.select_one("SELECT 1::Int64")
          # => {"CAST('1', 'Int64')" => "1"}
          # lago-api(staging)> Clickhouse::BaseRecord.connection.select_one("SELECT 1::Int32")
          # => {"CAST('1', 'Int32')" => 1}
          # ```
          # To keep consistency with the PG implementation, we call `#to_i` on the value.
          rows.map do |(timestamp, difference, cumul, second_duration, period_ratio)|
            [timestamp, difference, cumul, second_duration.to_i, period_ratio]
          end
        end
      end

      def recurring_events_cte_queries(period, select:, deduplicated_columns:)
        return events_cte_queries(select:, deduplicated_columns: deduplicated_columns + %w[enriched_at]) if period.nil?

        query = arel_table
        query = apply_arel_grouped_by_values(query) if grouped_by_values?
        query = arel_filters_scope(query)

        {
          "events_enriched" => snapshot_delta_events_sql(period, deduplicated_columns:),
          "events" => query.project(select).to_sql(::Clickhouse::EventsEnriched)
        }
      end

      # The events dated after the period and the late ones are read in two branches rather than
      # one OR, so that the first is pruned by the primary key and the second by the enriched_at index.
      # The branches cannot share a deduplication key, as the timestamp is part of it.
      #
      # Under FINAL, the exact mode reads back every granule of the key range that the enriched_at
      # index pruned. The late branch turns it off: the latest copy of an event is ingested last,
      # so its granule passes the index and FINAL still picks it over the older ones.
      def snapshot_delta_events_sql(period, deduplicated_columns:)
        [
          "#{snapshot_delta_select_sql(deduplicated_columns)} AND #{sql_condition("timestamp > ?", period.to_datetime)}",
          late_events_sql(period, deduplicated_columns:)
        ].join(" UNION ALL ")
      end

      def late_events_sql(period, deduplicated_columns:)
        "#{snapshot_delta_select_sql(deduplicated_columns)} " \
          "AND #{sql_condition("timestamp <= ? AND enriched_at > ?", period.to_datetime, period.watermark)}" \
          "#{inexact_final_skip_indexes_sql}"
      end

      def snapshot_delta_select_sql(deduplicated_columns)
        columns = (dedup_key_columns + deduplicated_columns + %w[properties enriched_at]).uniq.join(", ")

        "SELECT #{columns} FROM #{events_table} FINAL " \
          "WHERE #{deduplicated_events_where_sql(from_datetime: nil, to_datetime: applicable_to_datetime)}"
      end

      # ClickHouse knows the setting from 25.5: an older server needs it turned off.
      def inexact_final_skip_indexes_sql
        return "" if ActiveModel::Type::Boolean.new.cast(ENV["LAGO_DISABLE_CLICKHOUSE_INEXACT_FINAL"])

        " SETTINGS use_skip_indexes_if_final_exact_mode = 0"
      end

      def recurring_sum_sql(watermark)
        <<~SQL.squish
          sum(#{wide_decimal_sql("events.property")}) AS value,
          #{sql_condition("sumIf(#{wide_decimal_sql("events.property")}, events.enriched_at <= ?)", watermark)} AS snapshot_value,
          count() AS events_count,
          #{sql_condition("countIf(events.enriched_at <= ?)", watermark)} AS snapshot_events_count
        SQL
      end

      def filters_scope(scope)
        matching_filters.each do |key, values|
          scope = scope.where("events_enriched.properties[?] IN (?)", key.to_s, values)
        end

        sql = ignored_filters_sql
        scope = scope.where.not(sql) if sql

        scope
      end

      def arel_filters_scope(scope)
        matching_filters.each do |key, values|
          scope = scope.where(
            Arel::Nodes::SqlLiteral.new(sanitized_property_name(key.to_s)).in(values.map(&:to_s))
          )
        end

        sql = ignored_filters_sql
        scope = scope.where(Arel::Nodes::Not.new(Arel::Nodes::SqlLiteral.new(sql))) if sql

        scope
      end

      # The condition the filters above apply, as one boolean expression, so that
      # Events::Stores::ChargeFiltersScan can evaluate it for every filter of a charge in one read.
      def filters_condition_sql(matching_filters: self.matching_filters, ignored_filters: self.ignored_filters)
        conditions = matching_filters.map do |key, values|
          sanitize_clickhouse_sql(
            ["events_enriched.properties[?] IN (?)", key.to_s, values.map(&:to_s)]
          )
        end

        ignored_sql = ignored_filters_sql(ignored_filters)
        conditions << "NOT (#{ignored_sql})" if ignored_sql

        return "1" if conditions.empty?

        conditions.map { "(#{it})" }.join(" AND ")
      end

      # An event is left out when it matches every key of one of the ignored filters.
      def ignored_filters_sql(ignored_filters = self.ignored_filters)
        conditions = ignored_filters.filter_map do |filters|
          properties, windows = BillingPeriodFilters::IgnoredFilter.split(filters)

          clause = properties.filter_map do |key, values|
            next if values.empty?

            sanitize_clickhouse_sql(
              ["(coalesce(events_enriched.properties[?], '') IN (?))", key.to_s, values.map(&:to_s)]
            )
          end
          next if clause.empty?

          if windows
            clause << windows.map do |from, to|
              if to
                sanitize_clickhouse_sql(["(events_enriched.timestamp >= ? AND events_enriched.timestamp < ?)", from, to])
              else
                sanitize_clickhouse_sql(["(events_enriched.timestamp >= ?)", from])
              end
            end.join(" OR ").then { "(#{it})" }
          end
          clause.join(" AND ")
        end

        conditions.map { "(#{it})" }.join(" OR ").presence
      end

      def apply_grouped_by_values(scope)
        grouped_by_values.each do |grouped_by, grouped_by_value|
          scope = if grouped_by_value.present?
            scope.where("events_enriched.properties[?] = ?", grouped_by, grouped_by_value)
          else
            scope.where("match(events_enriched.properties[?], ?)", grouped_by, BLANK_VALUE_PATTERN)
          end
        end

        scope
      end

      def apply_arel_grouped_by_values(query)
        grouped_by_values.each do |grouped_by, grouped_by_value|
          query = if grouped_by_value.present?
            query.where(Arel::Nodes::SqlLiteral.new(sanitized_property_name(grouped_by)).eq(grouped_by_value))
          else
            query.where(Arel::Nodes::SqlLiteral.new(blank_value_condition(grouped_by)))
          end
        end

        query
      end

      def sanitized_property_name(property = aggregation_property)
        sanitize_clickhouse_sql(
          ["events_enriched.properties[?]", property]
        )
      end

      # NOTE: returns the values for each groups
      #       The result format will be an array of hash with the format:
      #       [{ groups: { 'cloud' => 'aws', 'region' => 'us_east_1' }, value: 12.9 }, ...]
      def prepare_grouped_result(rows, timestamp: false, decimal: false, columns: grouped_by)
        rows.map do |row|
          last_group = timestamp ? -2 : -1

          result = {
            groups: build_groups(row.flatten[...last_group], columns:),
            value: decimal ? BigDecimal(row.last.presence || 0) : row.last
          }

          result[:timestamp] = row[-2] if timestamp

          result
        end
      end

      # NOTE: Same as prepare_grouped_result but the last two columns of each row are
      #       the aggregated value and the events count, returned as GroupedAggregationResult.
      def prepare_grouped_aggregated_values(rows, columns: grouped_by)
        rows.map do |row|
          flat = row.flatten

          GroupedAggregationResult.new(
            groups: build_groups(flat[...-2], columns:),
            value: flat[-2],
            events_count: flat[-1].presence&.to_i
          )
        end
      end

      # NOTE: Same as prepare_grouped_aggregated_values but the last three columns of each
      #       row are the prorated value, the non-prorated value and the events count,
      #       returned as GroupedProratedAggregationResult.
      def prepare_grouped_prorated_result(rows, columns: grouped_by)
        rows.map do |row|
          flat = row.flatten

          build_grouped_prorated_aggregation_result(
            groups: build_groups(flat[...-3], columns:),
            prorated_value: flat[-3],
            value: flat[-2],
            events_count: flat[-1]
          )
        end
      end

      # NOTE: parses the grouped weighted_sum rows. The last three columns of each row are the weighted
      #       aggregation, the sum of the differences (including the initial value) and the rows count
      #       (including the 2 boundary rows). Correction is delegated to build_grouped_weighted_result.
      def prepare_grouped_weighted_values(rows, initial_values, columns: grouped_by)
        rows.map do |row|
          flat = row.flatten

          build_grouped_weighted_result(
            groups: build_groups(flat[...-3], columns:),
            value: BigDecimal(flat[-3].presence || 0),
            variation_with_initial: BigDecimal(flat[-2].presence || 0),
            rows_count: flat[-1].to_i,
            initial_values:
          )
        end
      end

      # The organizations on the product events pipeline write their events to
      # product_events_enriched, keyed by contract (Events::KafkaProducerService). The queries
      # keep the events_enriched alias that every filter and aggregation reads.
      # Only the current pipeline is read: an organization that switches leaves its earlier
      # events in events_enriched, so it should switch with no ClickHouse history.
      def product_events?
        return @product_events if defined?(@product_events)

        @product_events = billing_context.organization.product_events_pipeline?
      end

      def events_table
        product_events? ? "product_events_enriched" : "events_enriched"
      end

      def raw_events_table
        product_events? ? "product_events_raw" : "events_raw"
      end

      def scope_column
        product_events? ? "external_contract_id" : "external_subscription_id"
      end

      def events_model
        product_events? ? ::Clickhouse::ProductEventsEnriched : ::Clickhouse::EventsEnriched
      end

      def dedup_key_columns
        return DEDUP_KEY_COLUMNS unless product_events?

        DEDUP_KEY_COLUMNS.map { (it == "external_subscription_id") ? scope_column : it }
      end

      def arel_table
        @arel_table ||= ::Clickhouse::EventsEnriched.arel_table
      end

      def wide_decimal_value
        Arel::Nodes::SqlLiteral.new(wide_decimal_sql("#{arel_table.name}.decimal_value"))
      end

      # ClickHouse rewrites sum(x * ratio) into sum(x) * ratio, so the value is widened before the product.
      def prorated_decimal_value(ratio)
        Arel::Nodes::InfixOperation.new(
          "*",
          wide_decimal_value,
          Arel::Nodes::Grouping.new(Arel::Nodes::SqlLiteral.new(ratio.to_s))
        )
      end

      def grouped_arel_columns(columns = grouped_by)
        names = Array.new(columns.count) { |i| "g_#{i}" }
        [
          columns.map.with_index { |col, i| Arel::Nodes::SqlLiteral.new(sanitized_group_name(col)).as("g_#{i}") },
          names.join(", ")
        ]
      end

      # A whitespace-only value is one group with a missing one, which reads as ''
      def sanitized_group_name(property)
        "if(#{blank_value_condition(property)}, '', #{sanitized_property_name(property)})"
      end

      def blank_value_condition(property)
        sanitize_clickhouse_sql(["match(events_enriched.properties[?], ?)", property, BLANK_VALUE_PATTERN])
      end

      def grouped_by_columns(values)
        grouped_by.map { |g| quote(values[g] || "") }
      end

      delegate :count, to: :grouped_by, prefix: true

      def operation_type_sql
        "events_enriched.sorted_properties['operation_type']"
      end

      def formatted_weighted_sum_initial_values(initial_values)
        formatted_initial_values = grouped_count.map do |group|
          value = 0
          previous_group = initial_values.find { |g| g[:groups] == group.groups }
          value = previous_group[:value] if previous_group
          {groups: group.groups, value:}
        end

        initial_values.each do |initial_value|
          next if formatted_initial_values.find { |g| g[:groups] == initial_value[:groups] }

          formatted_initial_values << initial_value
        end

        formatted_initial_values
      end
    end
  end
end
