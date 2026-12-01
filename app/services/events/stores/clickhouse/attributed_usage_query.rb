# frozen_string_literal: true

module Events
  module Stores
    module Clickhouse
      # Attributed usage of one tree level: one row per attribution value, ranked, with the totals of
      # the whole level.
      #
      # Each event is priced on its own row: the charge's price lookup resolves the rank of the filter
      # pricing it, and the rank picks the unit amount. The rows are then grouped by the attribution
      # value only, into a fixed set of cells (units, amount, events) per charge, so the number of
      # filters never adds groups. A split charge gets one cell per filter it lists, plus the default
      # one. The filters it does not list still count in the amount of their row, and in its
      # split_units, the units of the whole split charge.
      #
      # Ranking and level totals are window functions over every group, computed before paging. The
      # unattributed usage (empty value) is ranked in its own partition, and the query returns it
      # along with the page and the first ranked row, which always carries the level totals. With a
      # search, the groups count and the page only cover the matching values, as the client pages
      # through them, while the totals stay those of the whole level.
      #
      # The scan may be split across replicas (ClickHouse Cloud): one replica per 50M rows estimated
      # to be read, up to 8, so a small subscription stays on one replica, where coordination would
      # cost more than it saves. A server without replicas ignores these settings.
      class AttributedUsageQuery
        include Events::Stores::Utils::ClickhouseSqlHelpers

        ChargeColumn = Data.define(:charge_id, :code, :count, :unit_amount_cents, :lookup, :split_filter_ids)
        Cell = Data.define(:charge_id, :charge_filter_id, :priced, :column_index, :rank)

        SCALE = 12
        CHECK_MAX_EXECUTION_TIME = 2
        ORDERS = {"amount" => "amount", "units" => "units", "events_count" => "events"}.freeze
        DROPPED_CONNECTION_ERRORS = [IOError, Errno::ECONNRESET, Errno::ECONNABORTED, OpenSSL::SSL::SSLError].freeze

        def initialize(organization_id:, external_subscription_id:, from_datetime:, to_datetime:, group_key:, label_filters:,
          charge_columns:, order_by:, search:, limit:, offset:, deduplicate:, max_groups:, max_execution_time:)
          @organization_id = organization_id
          @external_subscription_id = external_subscription_id
          @from_datetime = from_datetime
          @to_datetime = to_datetime
          @group_key = group_key
          @label_filters = label_filters
          @charge_columns = charge_columns
          @order_by = order_by
          @search = search
          @limit = limit
          @offset = offset
          @deduplicate = deduplicate
          @max_groups = max_groups
          @max_execution_time = max_execution_time
        end

        def cells
          @cells ||= charge_columns.each_with_index.flat_map do |column, index|
            priced = !column.unit_amount_cents.nil?

            if column.split_filter_ids
              column.split_filter_ids.zip(split_ranks(column)).map { |filter_id, rank| Cell.new(column.charge_id, filter_id, priced, index, rank) } +
                [Cell.new(column.charge_id, nil, priced, index, default_rank(column))]
            else
              [Cell.new(column.charge_id, nil, priced, index, nil)]
            end
          end
        end

        def rows
          retried = false

          begin
            ::Clickhouse::BaseRecord.with_connection do |connection|
              connection.with_settings(**Events::Stores::Utils::ClickhouseConnection::QUERY_SETTINGS) do
                connection.select_all(query).to_a
              end
            end
          rescue ActiveRecord::ActiveRecordError => e
            # ClickHouse may close a keep-alive socket the adapter still reuses, and Net::HTTP does
            # not replay a POST. The socket is closed by then, so the retry opens a new one.
            raise if retried || DROPPED_CONNECTION_ERRORS.none? { e.cause.is_a?(it) }

            retried = true
            retry
          end
        end

        # The skip index on enriched_at keeps this to the granules ingested since, whatever the window.
        # A timeout throws: breaking would return no row, which reads as nothing ingested.
        def ingested_since?(time)
          sql = <<~SQL.squish
            SELECT 1 FROM events_enriched
            WHERE #{where_sql} AND #{sql_condition("enriched_at > ?", time)}
            LIMIT 1
            SETTINGS max_execution_time = #{CHECK_MAX_EXECUTION_TIME}, timeout_overflow_mode = 'throw'
          SQL

          ::Clickhouse::BaseRecord.with_connection { |connection| connection.select_value(sql).present? }
        end

        def query
          @query ||= <<~SQL.squish
            SELECT
              node, rank, in_page, groups_count,
              #{value_names.join(", ")},
              #{value_names.map { "total_#{it}" }.join(", ")}
            FROM (
              SELECT *, #{page_condition_sql} AS in_page
              FROM (
                SELECT *,
                  row_number() OVER ranked AS rank,
                  #{groups_count_sql} OVER level AS groups_count,
                  #{search_rank_sql}
                  #{level_windows_sql}
                FROM (
                  SELECT
                    node,
                    #{cells_sql.join(", ")},
                    #{amount_sql} AS amount,
                    #{charge_units_sql} AS units,
                    #{split_units_sql}
                    count() AS events
                  FROM (
                    SELECT #{event_columns_sql.join(", ")}
                    FROM events_enriched#{" FINAL" if deduplicate}
                    WHERE #{where_sql}
                  )
                  GROUP BY node
                )
                WINDOW
                  level AS (PARTITION BY node = ''),
                  ranked AS (PARTITION BY node = '' ORDER BY #{ORDERS.fetch(order_by)} DESC, node ASC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
              )
            )
            WHERE node = '' OR rank = 1 OR in_page
            ORDER BY node = '' ASC, rank ASC
            SETTINGS
              max_rows_to_group_by = #{Integer(max_groups)},
              group_by_overflow_mode = 'throw',
              max_execution_time = #{Integer(max_execution_time)},
              timeout_overflow_mode = 'throw',
              enable_parallel_replicas = 1,
              max_parallel_replicas = 8,
              parallel_replicas_min_number_of_rows_per_replica = 50000000
          SQL
        end

        private

        attr_reader :organization_id, :external_subscription_id, :from_datetime, :to_datetime, :group_key, :label_filters,
          :charge_columns, :order_by, :search, :limit, :offset, :deduplicate, :max_groups, :max_execution_time

        def cell_names
          @cell_names ||= cells.each_index.flat_map { ["units_#{it}", "amount_#{it}", "events_#{it}"] }
        end

        def event_columns_sql
          columns = [
            "#{label_sql(group_key)} AS node",
            "code",
            "toDecimal128(coalesce(decimal_value, 0), #{SCALE}) AS event_units"
          ]

          charge_columns.each_with_index do |column, index|
            columns << "if(#{code_condition(column)}, #{rank_sql(column)}, 0) AS rank_#{index}" if column.lookup
            columns << "#{price_sql(column, index)} AS price_#{index}" if column.unit_amount_cents
          end

          columns
        end

        # The best filter is the lowest rank found across the key sets; each lookup misses with the
        # default rank, which the prices array maps to the charge's own price.
        def rank_sql(column)
          lookups = column.lookup.key_sets.map do |keys, entries|
            values_sql = (keys.size == 1) ? property_sql(keys.first) : "concat(#{keys.map { property_sql(it) }.join(", char(31), ")})"

            "transform(#{values_sql}, [#{entries.keys.map { quote(it) }.join(", ")}], " \
              "CAST([#{entries.values.join(", ")}], 'Array(UInt32)'), toUInt32(#{default_rank(column)}))"
          end

          case lookups.size
          when 0 then "toUInt32(#{default_rank(column)})"
          when 1 then lookups.first
          else "least(#{lookups.join(", ")})"
          end
        end

        def price_sql(column, index)
          return decimal_sql(column.unit_amount_cents) unless column.lookup

          prices = (column.lookup.unit_amounts_cents + [column.unit_amount_cents]).map { quote(decimal_literal(it)) }
          "arrayElement(arrayMap(x -> toDecimal128(x, #{SCALE}), [#{prices.join(", ")}]), rank_#{index})"
        end

        def cells_sql
          cells.each_with_index.flat_map do |cell, index|
            column = charge_columns[cell.column_index]
            condition = code_condition(column)
            condition += " AND rank_#{cell.column_index} = #{cell.rank}" if cell.rank
            units = units_sql(column)
            amount = if cell.priced
              "sumIf(toDecimal128(#{units} * price_#{cell.column_index}, #{SCALE}), #{condition})"
            else
              decimal_sql(0)
            end

            ["sumIf(#{units}, #{condition}) AS units_#{index}", "#{amount} AS amount_#{index}", "countIf(#{condition}) AS events_#{index}"]
          end
        end

        def amount_sql
          amounts = cells.each_index.select { cells[it].priced }.map { "amount_#{it}" } + unlisted_amounts_sql
          amounts.any? ? amounts.join(" + ") : decimal_sql(0)
        end

        # The amount of the filters a split charge does not list, so a row is ranked on its whole amount.
        def unlisted_amounts_sql
          charge_columns.each_with_index.filter_map do |column, index|
            next unless column.unit_amount_cents && column.split_filter_ids
            next if column.split_filter_ids.size == column.lookup.filter_ids.size

            listed = [*split_ranks(column), default_rank(column)].join(", ")
            "sumIf(toDecimal128(#{units_sql(column)} * price_#{index}, #{SCALE}), #{code_condition(column)} AND rank_#{index} NOT IN (#{listed}))"
          end
        end

        def units_sql(column)
          column.count ? "toDecimal128(1, #{SCALE})" : "event_units"
        end

        # The units of every charge, listed filters or not, which rank the values on the units basis.
        def charge_units_sql
          charge_columns.map { "sumIf(#{units_sql(it)}, #{code_condition(it)})" }.join(" + ")
        end

        def level_windows_sql
          value_names.map { |name| "sum(#{name}) OVER level AS total_#{name}" }.join(", ")
        end

        def value_names
          @value_names ||= ["amount", "events", *("split_units" if split_column), *cell_names]
        end

        def split_column
          @split_column ||= charge_columns.find(&:split_filter_ids)
        end

        def split_units_sql
          return "" unless split_column

          "sumIf(#{units_sql(split_column)}, #{code_condition(split_column)}) AS split_units,"
        end

        def groups_count_sql
          search ? "sum(#{search_match_sql})" : "count()"
        end

        def search_rank_sql
          return "" unless search

          "sum(#{search_match_sql}) OVER ranked AS search_rank,"
        end

        def page_condition_sql
          first = Integer(offset) + 1
          last = Integer(offset) + Integer(limit)

          if search
            "node != '' AND #{search_match_sql} AND search_rank BETWEEN #{first} AND #{last}"
          else
            "node != '' AND rank BETWEEN #{first} AND #{last}"
          end
        end

        def search_match_sql
          "positionCaseInsensitiveUTF8(node, #{quote(search)}) > 0"
        end

        def where_sql
          conditions = [
            "organization_id = #{quote(organization_id)}",
            "external_subscription_id = #{quote(external_subscription_id)}",
            "code IN (#{quote_list(charge_columns.map(&:code).uniq)})",
            sql_condition("timestamp >= ? AND timestamp <= ?", from_datetime, to_datetime)
          ]

          label_filters.each do |key, values|
            conditions << "#{label_sql(key)} IN (#{quote_list(values)})"
          end

          conditions.join(" AND ")
        end

        def code_condition(column)
          "code = #{quote(column.code)}"
        end

        def label_sql(key)
          "attribution_labels[#{quote(key)}]"
        end

        def property_sql(key)
          "properties[#{quote(key.to_s)}]"
        end

        # Values coming from the API or the organization's configuration are quoted by the ClickHouse
        # adapter, which escapes backslashes that ClickHouse reads as escape characters inside a string.
        def quote_list(values)
          values.map { quote(it) }.join(", ")
        end

        def decimal_sql(value)
          "toDecimal128(#{quote(decimal_literal(value))}, #{SCALE})"
        end

        def split_ranks(column)
          column.split_filter_ids.map { column.lookup.filter_ids.index(it) + 1 }
        end

        def default_rank(column)
          column.lookup.filter_ids.size + 1
        end
      end
    end
  end
end
