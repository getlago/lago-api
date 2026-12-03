# frozen_string_literal: true

module RecurringAggregationSnapshots
  class FetchService < BaseService
    Snapshot = Data.define(:grouped_by, :units, :events_count, :presentation_breakdowns, :to_datetime, :watermark) do
      def initialize(events_count: 0, presentation_breakdowns: [], **)
        super
      end
    end

    # inherited: the period was closed by the previous subscription, whose invoices are not this one's
    Period = Data.define(:to_datetime, :watermark, :inherited) do
      def initialize(inherited: false, **)
        super
      end

      # Whether a weighted sum starts from this period's level. An older period misses the levels of the
      # periods billed since: only an own period no later invoice or processed close followed, as the events
      # dated since then are added to it. last_billed_charges_to_datetime is a block, as it queries the
      # invoices of a subscription or the billing operations of a contract card.
      def weighted_sum_start?(from_datetime)
        if to_datetime.between?(from_datetime - 1.second, from_datetime)
          true
        elsif inherited || to_datetime >= from_datetime
          false
        else
          last_billed_charges_to_datetime = yield
          !last_billed_charges_to_datetime&.after?(to_datetime)
        end
      end
    end

    Result = BaseResult[:snapshots, :period, :stale]

    # key: a SubscriptionKey or ContractKey; filter: the bucket read, a charge filter or a product filter
    # charge_period: a ChargePeriod shared by the buckets of the key, loaded once for all of them
    # grouped_by_values: returns only the snapshots of that group, as pay in advance reads one group
    # all_buckets: false loads only the filter's bucket, as pay in advance reads one. A charge_period
    # given carries its own choice, which the previous owner lookup follows too.
    # period_attributes: what the period must have been closed with (RecurringAggregationSnapshot.period_attributes)
    def initialize(
      key:, filter:, grouped_by_keys:, from_datetime:, charge_period: nil, grouped_by_values: nil, all_buckets: true,
      period_attributes: {}
    )
      @key = key
      @filter = filter
      @grouped_by_keys = grouped_by_keys
      @from_datetime = from_datetime
      @grouped_by_values = grouped_by_values.presence && normalized_group(grouped_by_values)
      @charge_period = charge_period || ChargePeriod.new(
        key:, from_datetime:, grouped_by_values: @grouped_by_values, grouped_by_keys: Array(grouped_by_keys),
        filter_ids: (all_buckets ? nil : [filter&.id].compact), period_attributes:
      )

      super
    end

    # Returns the snapshots of the latest period closed before from_datetime, one per group with
    # units or events, and that period. Both are nil when the aggregation must fall back to a full scan.
    # stale: a period was closed but its snapshots no longer apply, so levels cached before it are stale too.
    def call
      own = own_period
      period = own || previous_period
      marker, records = period
      unless reusable?(marker, records)
        result.stale = !period.nil?
        return result
      end

      result.stale = false
      result.period = Period.new(to_datetime: marker.to_datetime, watermark: marker.watermark, inherited: own.nil?)
      snapshots = records.select { in_group?(it) }.map { to_snapshot(it) }
      result.snapshots = ungrouped_read? ? ungrouped(snapshots) : snapshots
      result
    end

    private

    attr_reader :key, :filter, :grouped_by_keys, :from_datetime, :charge_period, :grouped_by_values

    def own_period
      period = charge_period.period(filter:)
      marker, records = period
      (marker && records.empty? && filter_edited_since?(marker)) ? [] : period
    end

    def previous_period
      key.previous_period(filter:, all_buckets: charge_period.all_buckets?, grouped_by_values:, grouped_by_keys: Array(grouped_by_keys))
    end

    def reusable?(marker, records)
      marker.present? && (ungrouped_read? || records.all? { same_grouped_by_keys?(it) })
    end

    def ungrouped_read?
      Array(grouped_by_keys).empty?
    end

    # Groups collapse exactly: a read without group keys (usage with skip_grouping, a charge no longer
    # grouped) starts from the sum of the groups.
    def ungrouped(snapshots)
      return snapshots if snapshots.all? { it.grouped_by.empty? }

      breakdowns = snapshots.flat_map(&:presentation_breakdowns).group_by { it[:groups] }.map do |groups, items|
        {groups:, value: items.sum(BigDecimal(0)) { BigDecimal(it[:value].to_s) }.to_s("F")}.freeze
      end

      [
        Snapshot.new(
          grouped_by: {}.freeze,
          units: snapshots.sum(BigDecimal(0), &:units),
          events_count: snapshots.sum(&:events_count),
          presentation_breakdowns: breakdowns.freeze,
          to_datetime: snapshots.first.to_datetime,
          watermark: snapshots.first.watermark
        )
      ]
    end

    # Snapshots grouped on other keys cannot be regrouped, only a full scan can. Checked on the
    # bucket's own rows, as a filter can group on other keys than the default bucket holding the marker.
    def same_grouped_by_keys?(record)
      record.grouped_by.keys.sort == Array(grouped_by_keys).map(&:to_s).sort
    end

    # An empty bucket has no row to compare grouping keys with, and an edit of the filter's
    # properties can regroup units that netted to zero into non-zero groups
    def filter_edited_since?(marker)
      filter.present? && filter.updated_at > marker.watermark
    end

    # A group without a snapshot had neither units nor events at the period, so it starts from zero.
    # Same match as of_group, which also loads one snapshot of another group per bucket.
    def in_group?(record)
      grouped_by_values.nil? || record.grouped_by.slice(*grouped_by_values.keys) == grouped_by_values
    end

    # The stores group a blank value with a missing one, so a snapshot holds an event's "" as nil
    def normalized_group(grouped_by)
      grouped_by.to_h { |key, value| [key.to_s, value&.to_s.presence] }
    end

    def to_snapshot(record)
      Snapshot.new(
        grouped_by: record.grouped_by.freeze,
        units: record.units,
        events_count: record.events_count,
        presentation_breakdowns: record.presentation_breakdowns.map { it.symbolize_keys.freeze }.freeze,
        to_datetime: record.to_datetime,
        watermark: record.watermark
      )
    end
  end
end
