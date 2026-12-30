# frozen_string_literal: true

module RealtimeUsage
  # Reads the pre-aggregated usage of one subscription over one window from the ClickHouse
  # buckets, and the parts of the window they miss from the events. A failed read is a service
  # failure, which leaves the caller reading events: an unreachable ClickHouse has to make
  # current usage slow, not broken, so the read never raises.
  class FetchBucketsService < BaseService
    Result = BaseResult[:usage_buckets]

    # One query must answer a plan mixing aggregation types, so the read selects every combine.
    # Keyed by the names the stream writes, the events processor's, without the `_agg` suffix.
    UNITS_BY_AGGREGATION_TYPE = {
      "max" => :max_units,
      "latest" => :latest_units
    }.freeze

    def initialize(subscription:, boundaries:, charges:)
      @subscription = subscription
      @boundaries = boundaries
      @charges = charges

      super
    end

    def call
      return result unless RealtimeUsage.enabled?(organization)
      return result if charges.empty?
      return result if rows.nil?

      result.usage_buckets = Events::Stores::UsageBucketSet.new(totals:, grouped_totals:)
      result
    rescue *READ_ERRORS => e
      Sentry.capture_exception(e)
      result.service_failure!(code: "usage_buckets_read_failure", message: e.message, error: e)
    end

    private

    attr_reader :subscription, :boundaries, :charges

    def organization
      @organization ||= subscription.organization
    end

    def totals
      rows.each_with_object({}) do |row, acc|
        key = [row[:charge_id], row[:charge_filter_id]]
        acc[key] = combine_totals(acc[key], row)
      end
    end

    def grouped_totals
      rows.each_with_object({}) do |row, acc|
        next if row[:groups].empty?

        groups = (acc[[row[:charge_id], row[:charge_filter_id]]] ||= {})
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

    # Nil when the window is split and its buckets are empty: the pipeline may lag, and an empty set would
    # serve a recurring charge the events before the wall as zero. Every charge reads its events instead,
    # as when the plan holds too many filters to scan them all.
    def rows
      return @rows if defined?(@rows)

      @rows = if raw_windows.any? && raw_scan.too_large?
        nil
      elsif bucket_window.nil?
        raw_rows
      else
        bucket_rows = Events::Stores::Utils::ClickhouseConnection.with_retry { fetch_rows }

        if bucket_rows.empty?
          raw_windows.empty? ? [] : nil
        else
          bucket_rows + raw_rows
        end
      end
    end

    def raw_rows
      return [] if raw_windows.empty?

      started_at = Time.current
      rows = raw_scan.rows
      log_raw_read(Time.current - started_at, rows.size)
      rows
    end

    def raw_scan
      @raw_scan ||= RawWindowsScan.new(subscription:, charges:, windows: raw_windows)
    end

    def log_raw_read(duration, rows_count)
      Yabeda.realtime_usage.raw_window_read_duration.measure({part: raw_part}, duration)
      Rails.logger.info(
        "[realtime_usage] raw window read part=#{raw_part} organization_id=#{organization.id} " \
        "subscription_id=#{subscription.id} duration_ms=#{(duration * 1000).round} rows=#{rows_count}"
      )
    end

    def raw_part
      return "whole" if bucket_window.nil?

      parts = []
      parts << "head" if bucket_window.begin > boundaries.charges_from_datetime
      parts << "tail" if terminated_mid_bucket?
      parts.join("_and_")
    end

    def fetch_rows
      Clickhouse::UsageBucket
        .where(organization_id: organization.id, subscription_id: subscription.id, charge_id: charge_ids)
        .where(bucket: bucket_window, is_deleted: 0)
        .group(:charge_id, :charge_filter_id, :grouped_by, :aggregation_type)
        .pluck(Arel.sql(<<~SQL.squish))
          charge_id, charge_filter_id, grouped_by, aggregation_type,
          sum(units), max(units), argMax(units, last_event_at), max(last_event_at), sum(events_count),
          sum(precise_total_amount_cents)
        SQL
        .map do |charge_id, charge_filter_id, grouped_by, aggregation_type, sum_units, max_units, latest_units, last_event_at, events_count, precise_total_amount_cents|
          units = {sum_units:, max_units:, latest_units:}
            .fetch(UNITS_BY_AGGREGATION_TYPE.fetch(aggregation_type, :sum_units))

          {
            charge_id:,
            charge_filter_id:,
            groups: expected_groups(charge_id, charge_filter_id, parse_groups(grouped_by)),
            aggregation_type:,
            units: units.to_d,
            last_event_at: last_event_at.to_time,
            events_count: events_count.to_i,
            precise_total_amount_cents: precise_total_amount_cents.to_d
          }
        end
    end

    def charge_ids
      @charge_ids ||= charges.map(&:id)
    end

    # Regrouped on the charge's current keys, as the events store groups: buckets written before a
    # key was added never recorded its value, so they count under nil rather than being dropped.
    def expected_groups(charge_id, charge_filter_id, groups)
      expected_group_keys(charge_id, charge_filter_id).index_with { groups[it] }
    end

    def expected_group_keys(charge_id, charge_filter_id)
      @expected_group_keys ||= {}
      @expected_group_keys[[charge_id, charge_filter_id]] ||= begin
        charge = charges_by_id.fetch(charge_id)
        charge_filter = charge.filters.find { it.id == charge_filter_id }

        Fees::ChargeService::Sources::Charge.new(charge:, boundaries: nil, charge_filter:).pricing_group_keys
      end
    end

    def charges_by_id
      @charges_by_id ||= charges.index_by(&:id)
    end

    # The stream writes an absent group value as "", where the events store returns nil.
    def parse_groups(grouped_by)
      JSON.parse(grouped_by.presence || "{}").transform_values(&:presence)
    end

    # Whole buckets, from the wall the buckets are complete from. The pipeline can tie the events of a
    # successor to a subscription until it learns of its termination, so a termination inside a bucket
    # ends the window before that bucket.
    def bucket_window
      return @bucket_window if defined?(@bucket_window)

      from = [
        RealtimeUsage.floor_to_bucket(boundaries.charges_from_datetime),
        RealtimeUsage.buckets_complete_from(subscription, charges)
      ].max
      to = if terminated_mid_bucket?
        RealtimeUsage.floor_to_bucket(subscription.terminated_at)
      else
        RealtimeUsage.ceil_to_bucket(boundaries.charges_to_datetime)
      end

      @bucket_window = (from < to) ? Range.new(from, to, true) : nil
    end

    # The parts of the window the buckets leave out, read from the events.
    def raw_windows
      @raw_windows ||= begin
        from = boundaries.charges_from_datetime
        to = boundaries.charges_to_datetime
        to = [to, subscription.terminated_at].min if subscription.terminated_at

        if bucket_window.nil?
          [RawWindowsScan::Window.new(from:, to:)]
        else
          windows = []
          windows << RawWindowsScan::Window.new(from:, before: bucket_window.begin) if bucket_window.begin > from
          windows << RawWindowsScan::Window.new(from: bucket_window.end, to:) if terminated_mid_bucket?
          windows
        end
      end
    end

    def terminated_mid_bucket?
      terminated_at = subscription.terminated_at
      return false if terminated_at.nil? || RealtimeUsage.floor_to_bucket(terminated_at) == terminated_at

      RealtimeUsage.floor_to_bucket(terminated_at) < RealtimeUsage.ceil_to_bucket(boundaries.charges_to_datetime)
    end
  end
end
