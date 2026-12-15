# frozen_string_literal: true

module RealtimeUsage
  # Reads the pre-aggregated usage of a contract's billing segments from the ClickHouse product
  # buckets, in one query. As in FetchBucketsService, a failed read is a service failure that leaves
  # the caller reading events, and the read never raises.
  #
  # The set is keyed by [segment key, product filter id] in place of [charge id, charge filter id]:
  # a card of a cycle-scoped obligation prices several segments, each over its own window.
  # `served_segment_keys` names the segments the set answers; any other one reads its events.
  #
  # A row holds every product filter its events matched, not the one billing them: a segment ranks
  # the filters it prices first (Sources::BillingSegment#filter_precedence), from its customer-local
  # dates, which the pipeline does not know. So each segment picks the winner of every matched set
  # as it does for an event, and keeps the rows its own filter wins.
  class FetchProductBucketsService < BaseService
    Result = BaseResult[:usage_buckets, :served_segment_keys]

    # RisingWave ties an event to its contract, product and filters with the rows of the moment it
    # processes it, where Rails prices with today's. A change made after a segment opened may have
    # left earlier events out, or under another filter, so that segment reads its events. The margin
    # covers the replication lag of a change made just before.
    DIMENSION_CHANGE_MARGIN = 15.minutes
    # The cards a contract is created with are saved seconds after it (6.7 s at most in production).
    CREATED_WITH_CONTRACT_MARGIN = 1.minute
    # How far ahead of the contract's creation an event processed before it is looked for.
    EARLY_EVENT_HORIZON = 1.day

    def self.segment_key(billing_segment)
      "#{billing_segment.contract_rate_card_id}/#{billing_segment.started_at.utc.iso8601(6)}"
    end

    def initialize(contract:, billing_segments:)
      @contract = contract
      @billing_segments = billing_segments

      super
    end

    def call
      return result unless RealtimeUsage.enabled?(organization)
      return result if candidate_segments.empty?

      # Only the ClickHouse read and its mapping are rescued: a Postgres error stays an error.
      begin
        rows
      rescue *READ_ERRORS => e
        Sentry.capture_exception(e)
        return result.service_failure!(code: "usage_buckets_read_failure", message: e.message, error: e)
      end
      # An empty read is no proof the pipeline wrote these windows, which a lagging pipeline
      # cannot be told apart from: the events are read. As for a subscription, the check is for the
      # whole read, so a segment without rows next to one with rows is served a zero.
      return result if rows.empty?

      billed_rows, refused_keys = bill_rows
      served_keys = candidate_segments.map { self.class.segment_key(it) }.to_set - refused_keys
      served_rows = billed_rows.select { served_keys.include?(it[:key].first) }

      result.usage_buckets = Events::Stores::UsageBucketSet.new(
        totals: totals(served_rows),
        grouped_totals: grouped_totals(served_rows)
      )
      result.served_segment_keys = served_keys.freeze
      result
    end

    private

    attr_reader :contract, :billing_segments

    def organization
      @organization ||= contract.organization
    end

    # The segments the buckets can answer before reading them: a supported card, a window on
    # bucket walls (a bucket is summed whole), and no change to what ties its events to it.
    def candidate_segments
      @candidate_segments ||= billing_segments.select do |segment|
        on_bucket_walls?(segment) &&
          RealtimeUsage.supported_billing_segment?(Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: segment)) &&
          !dimensions_changed?(segment)
      end
    end

    # Segments start on customer-local midnights, so this only rules out the unexpected.
    def on_bucket_walls?(segment)
      [segment.started_at, BillingSegment.exclusive_end(segment.ended_at)].all? do |time|
        RealtimeUsage.floor_to_bucket(time) == time
      end
    end

    def dimensions_changed?(segment)
      changed_at = dimensions_changed_at.fetch(product_id_of(segment))
      changed_at.present? && changed_at > segment.started_at - DIMENSION_CHANGE_MARGIN
    end

    # Per product, the latest change to what the pipeline matched its events with: the contract
    # gaining the product (its first live card), the product, its metric, and their filters. A card
    # added for a product the contract already had changes nothing: rows have no card. Of the product
    # and its metric only a discard counts: the pipeline reads the product's metric and type, set once,
    # and the metric's code, aggregation type, field name, expression and recurring flag, which
    # BillableMetrics::UpdateService leaves unchanged while a product uses the metric.
    def dimensions_changed_at
      @dimensions_changed_at ||= begin
        products = billing_segments.map { it.contract_rate_card.rate_card.product }.uniq
        product_ids = products.map(&:id)
        metric_ids = products.map(&:billable_metric_id)

        first_cards = contract.applied_rate_cards
          .joins(:rate_card)
          .where(rate_cards: {product_id: product_ids})
          .reorder(nil).group("rate_cards.product_id")
          .minimum("contract_rate_cards.created_at")
        product_filters = ProductFilter.with_discarded
          .where(product_id: product_ids)
          .reorder(nil).group(:product_id)
          .maximum(Arel.sql(last_change_sql("product_filters")))
        product_filter_values = ProductFilterValue.with_discarded
          .joins("INNER JOIN product_filters ON product_filters.id = product_filter_values.product_filter_id")
          .where(product_filters: {product_id: product_ids})
          .reorder(nil).group("product_filters.product_id")
          .maximum(Arel.sql(last_change_sql("product_filter_values")))
        metric_filters = BillableMetricFilter.with_discarded
          .where(billable_metric_id: metric_ids)
          .reorder(nil).group(:billable_metric_id)
          .maximum(Arel.sql(last_change_sql("billable_metric_filters")))

        exempt_ids = exempt_product_ids(products, first_cards)

        products.to_h do |product|
          [
            product.id,
            [
              (first_cards[product.id] unless exempt_ids.include?(product.id)),
              product.deleted_at,
              product.billable_metric.deleted_at,
              product_filters[product.id],
              product_filter_values[product.id],
              metric_filters[product.billable_metric_id]
            ].compact.max
          ]
        end
      end
    end

    # A contract's first segment opens at the local midnight, before the contract and its cards are
    # created. RisingWave tied every event of that segment to the contract unless one was processed
    # before the contract existed, as the events of a backdated contract often were.
    def exempt_product_ids(products, first_cards)
      return Set.new if contract.started_at.nil? || contract.started_at < contract.created_at - DIMENSION_CHANGE_MARGIN
      # Events received just before the creation may not have reached ClickHouse yet.
      return Set.new if Time.current < contract.created_at + DIMENSION_CHANGE_MARGIN

      exempt = products.select do |product|
        first_card_at = first_cards[product.id]
        first_card_at.present? &&
          first_card_at <= contract.created_at + CREATED_WITH_CONTRACT_MARGIN &&
          first_card_at > segments_of(product).map(&:started_at).min - DIMENSION_CHANGE_MARGIN
      end
      return Set.new if exempt.empty? || events_before_contract?(exempt)

      exempt.map(&:id).to_set
    end

    # No event can be processed in the past, so the answer holds until the segments end.
    def events_before_contract?(products)
      segments = products.flat_map { segments_of(it) }
      from = segments.map(&:started_at).min
      codes = products.map { it.billable_metric.code }.uniq.sort
      cache_key = ["realtime_usage/events_before_contract", contract.id, from.to_i, *codes].join("/")

      Rails.cache.fetch(cache_key, expires_at: segments.map { BillingSegment.exclusive_end(it.ended_at) }.max) do
        Events::Stores::Utils::ClickhouseConnection.with_retry do
          Clickhouse::ProductEventsEnriched
            .where(organization_id: organization.id, code: codes, external_contract_id: contract.external_id)
            .where(timestamp: from...(contract.created_at + EARLY_EVENT_HORIZON))
            .where("enriched_at < ?", contract.created_at)
            .limit(1)
            .pluck(Arel.sql("1"))
            .any?
        end
      end
    rescue *READ_ERRORS => e
      Sentry.capture_exception(e)
      true
    end

    def segments_of(product)
      billing_segments.select { product_id_of(it) == product.id }
    end

    # A discard may skip `updated_at`.
    def last_change_sql(table)
      "GREATEST(#{table}.updated_at, COALESCE(#{table}.deleted_at, #{table}.updated_at))"
    end

    # A segment refuses the whole read when a row it covers was written under another aggregation
    # type (the metric changed) or without one of its group keys (a rate override, or keys added
    # after the events): it reads its events.
    def bill_rows
      refused_keys = Set.new
      billed_rows = []

      rows.each do |row|
        segments_by_product.fetch(row[:product_id]).each do |segment|
          next unless row[:in_windows][window_index(segment)] == 1

          key = self.class.segment_key(segment)
          next if refused_keys.include?(key)

          keys = group_keys(segment)
          if row[:aggregation_type] != stream_aggregation_type(segment) || !keys.all? { row[:groups].key?(it) }
            refused_keys << key
            next
          end
          next unless billed_by?(segment, row[:matched_filter_ids])

          billed_rows << row.merge(key: [key, filter_id_of(segment) || ""], groups: keys.index_with { row[:groups][it] })
        end
      end

      [billed_rows, refused_keys]
    end

    def totals(billed_rows)
      billed_rows.each_with_object({}) do |row, acc|
        acc[row[:key]] = combine_totals(acc[row[:key]], row)
      end
    end

    def grouped_totals(billed_rows)
      billed_rows.each_with_object({}) do |row, acc|
        next if row[:groups].empty?

        groups = (acc[row[:key]] ||= {})
        groups[row[:groups]] = combine_totals(groups[row[:groups]], row)
      end
    end

    def combine_totals(totals, row)
      row_totals = Events::Stores::UsageBucketSet::Totals.new(
        aggregation_type: row[:aggregation_type],
        units: row[:units],
        events_count: row[:events_count],
        last_event_at: row[:last_event_at],
        precise_total_amount_cents: row[:precise_total_amount_cents]
      )

      totals ? totals.combine(row_totals) : row_totals
    end

    def rows
      @rows ||= Events::Stores::Utils::ClickhouseConnection.with_retry { fetch_rows }.map do |row|
        product_id, matched_filter_ids, grouped_by, aggregation_type, in_windows, sum_units, max_units, latest_units, last_event_at, events_count, precise_total_amount_cents = row
        units = {sum_units:, max_units:, latest_units:}
          .fetch(FetchBucketsService::UNITS_BY_AGGREGATION_TYPE.fetch(aggregation_type, :sum_units))

        {
          product_id:,
          matched_filter_ids: matched_filter_ids.split(","),
          groups: parse_groups(grouped_by),
          aggregation_type:,
          in_windows:,
          units: units.to_d,
          last_event_at: last_event_at.to_time,
          events_count: events_count.to_i,
          precise_total_amount_cents: precise_total_amount_cents.to_d
        }
      end
    end

    # Grouped by the windows a row falls in, so that one read serves every segment of the contract,
    # on windows that may differ per card and overlap across products.
    def fetch_rows
      Clickhouse::ProductUsageBucket
        .where(organization_id: organization.id, contract_id: contract.id, is_deleted: 0)
        .where(product_id: segments_by_product.keys)
        .where(bucket: windows.map(&:begin).min...windows.map(&:end).max)
        .group(:product_id, :matched_filter_ids, :grouped_by, :aggregation_type, Arel.sql(in_windows_sql))
        .pluck(Arel.sql(<<~SQL.squish))
          product_id, matched_filter_ids, grouped_by, aggregation_type, #{in_windows_sql},
          sum(units), max(units), argMax(units, last_event_at), max(last_event_at), sum(events_count),
          sum(precise_total_amount_cents)
        SQL
    end

    def segments_by_product
      @segments_by_product ||= candidate_segments.group_by { product_id_of(it) }
    end

    def windows
      @windows ||= candidate_segments.map { window(it) }.uniq
    end

    def window_index(segment)
      @window_indexes ||= windows.each_with_index.to_h
      @window_indexes.fetch(window(segment))
    end

    def window(segment)
      Range.new(segment.started_at, BillingSegment.exclusive_end(segment.ended_at), true)
    end

    def in_windows_sql
      @in_windows_sql ||= "[#{windows.map { in_window_sql(it) }.join(", ")}]"
    end

    def in_window_sql(window)
      Clickhouse::ProductUsageBucket.sanitize_sql_array(
        ["toUInt8(bucket >= ? AND bucket < ?)", window.begin.utc, window.end.utc]
      )
    end

    # Rails' own matching (Events::BillingPeriodFilters::EventMatchingService) over the filters the
    # events matched: the segment's priced filters first, then the usual precedence. A segment
    # without a filter bills the rows matching none.
    def billed_by?(segment, matched_ids)
      @winners ||= {}
      winner = @winners.fetch([segment, matched_ids]) do
        source = filter_source(segment)
        @winners[[segment, matched_ids]] = source.filters
          .select { matched_ids.include?(it.id) }
          .min_by { source.filter_precedence(it) }
      end

      winner&.id == filter_id_of(segment)
    end

    def filter_source(segment)
      @filter_sources ||= {}
      @filter_sources[segment] ||= Events::BillingPeriodFilters::Sources::BillingSegment.new(billing_segment: segment, filter: nil)
    end

    # The stream names the type without the `_agg` suffix.
    def stream_aggregation_type(segment)
      segment.contract_rate_card.rate_card.product.billable_metric.aggregation_type.delete_suffix("_agg")
    end

    # The keys the segment prices with, a rate override's when it has one, as the events store groups.
    def group_keys(segment)
      @group_keys ||= {}
      @group_keys[segment] ||= Fees::ChargeService::MeteredItem.from_billing_segment(billing_segment: segment).pricing_group_keys
    end

    def product_id_of(segment)
      segment.contract_rate_card.rate_card.product_id
    end

    def filter_id_of(segment)
      segment.contract_rate_card.rate_card.product_filter_id
    end

    # The stream writes an absent group value as "", where the events store returns nil.
    def parse_groups(grouped_by)
      JSON.parse(grouped_by.presence || "{}").transform_values(&:presence)
    end
  end
end
