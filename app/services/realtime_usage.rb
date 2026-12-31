# frozen_string_literal: true

# Shared by the event store provider, the charge cache gate and the parity task, which must
# agree on what the buckets can answer.
module RealtimeUsage
  SUPPORTED_AGGREGATION_TYPES = %w[count_agg sum_agg max_agg latest_agg].freeze

  BUCKET_DURATION = 15.minutes

  # RisingWave ties an event to its subscription or contract, product and filters with the rows of the
  # moment it processes it. The margin covers the replication lag of a change made just before.
  DIMENSION_CHANGE_MARGIN = 15.minutes

  # Subscriptions activated after their creation, by a clock or the billing run, before start_recorded_at
  # existed: the longest delay measured between started_at and its write.
  UNRECORDED_START_DELAY = 1.hour

  # What the ClickHouse driver raises on a connection it cannot use, plus the two errors the
  # retry helper and the row mapping raise on their own.
  READ_ERRORS = [
    *Events::Stores::Utils::ClickhouseConnection::RETRYABLE_ERRORS,
    Events::Stores::Clickhouse::MemoryLimitError,
    JSON::ParserError
  ].freeze

  # percentage and custom walk individual events. dynamic reads the precise amounts the buckets
  # sum on sum rows, the only aggregation type a dynamic charge accepts.
  SUPPORTED_CHARGE_MODELS = %w[standard graduated package volume graduated_percentage dynamic].freeze

  # Covers the delay between adding the flag and the pipeline keeping the organization's events.
  COVERAGE_MARGIN = 1.hour

  # The longest current usage window of each plan interval, plus 2 days: the customer timezone and a timezone
  # change (up to 26 hours) can move its start before the period's.
  LONGEST_CURRENT_WINDOWS = {
    "weekly" => 9.days,
    "monthly" => 33.days,
    "quarterly" => 94.days,
    "semiannual" => 186.days,
    "yearly" => 368.days
  }.freeze

  FORCED_GATE_KEY = :lago_realtime_usage_forced_gate

  # A recurring charge falling back to the events under the forced gate, which the parity
  # comparison only opens on charges it found served.
  class RecurringFallbackError < StandardError; end

  # Replicas apply a write seconds apart, so a read after the bucket wait could land on one that lacks the bucket the
  # wait saw, or the raw events of charges served from the events store. On SharedMergeTree the replica syncs its
  # parts first, at a few ms per query; on non-replicated tables it is a no-op.
  CONSISTENT_READ_SETTINGS = {select_sequential_consistency: 1}.freeze

  class << self
    def consistent_reads(&)
      ::Clickhouse::BaseRecord.with_connection do |connection|
        connection.with_settings(**CONSISTENT_READ_SETTINGS, &)
      end
    end

    # Opens serving and the kill switch for the duration of the block. Reserved for the parity
    # comparison, which has to exercise the bucket path on an organization that only ingests;
    # production callers never open it.
    def with_forced_gate
      raise "RealtimeUsage gate already forced" if forced_gate?

      Thread.current[FORCED_GATE_KEY] = true
      begin
        yield
      ensure
        Thread.current[FORCED_GATE_KEY] = nil
      end
    end

    def forced_gate?
      Thread.current[FORCED_GATE_KEY].present?
    end

    # The override belongs to the ClickHouse migration comparison, which has to keep
    # comparing two event stores.
    def enabled?(organization)
      return false unless License.premium?
      return false if Events::Stores::StoreFactory.override
      return false unless Events::Stores::StoreFactory.supports_clickhouse?
      return false unless organization.clickhouse_events_store?
      return true if forced_gate?
      return false unless ActiveModel::Type::Boolean.new.cast(ENV["LAGO_REALTIME_USAGE_ENABLED"])

      organization.feature_flag_enabled?(:realtime_usage) && organization.realtime_usage_serving_starts_at.present?
    end

    # The buckets of a window opened before the ingestion miss its first events, and nothing in them tells.
    # The parity comparison runs before serving opens, so it only needs the ingestion to be old enough.
    def covers?(organization, window_start)
      covered_from = covered_from(organization)

      covered_from.present? && window_start.present? && window_start >= covered_from
    end

    # All the charges of a subscription share one window. Its start costs queries on the invoices, which every alert
    # trigger and wallet refresh would pay, so it is not computed when it cannot open before the covered date: it never
    # opens before the subscription started, nor longer ago than the plan's longest window.
    def covers_current_window?(subscription)
      covered_from = covered_from(subscription.organization)
      return false if covered_from.nil?
      return true if subscription.started_at && covered_from <= subscription.started_at

      longest_window = LONGEST_CURRENT_WINDOWS[subscription.plan.interval]
      return true if longest_window && covered_from <= Time.current - longest_window

      window_start = Subscriptions::DatesService
        .new_instance(subscription, Time.current, current_usage: true)
        .charges_from_datetime

      covers?(subscription.organization, window_start)
    end

    # A serving date set before the ingestion was old enough, by hand or before a recovery was recorded, would serve the
    # windows the buckets miss: the later of the two dates wins.
    def covered_from(organization)
      earliest = earliest_serving_start(organization)
      return earliest if forced_gate?

      serving_starts_at = organization.realtime_usage_serving_starts_at
      [serving_starts_at, earliest].max if serving_starts_at && earliest
    end

    def earliest_serving_start(organization)
      organization.realtime_usage_ingestion_started_at&.+(COVERAGE_MARGIN)
    end

    # On top of enabled?, so recurring sums roll back on their own without turning off the buckets
    # for the organization's other charges.
    def recurring_sum_enabled?(organization)
      forced_gate? || organization.feature_flag_enabled?(:realtime_usage_recurring_sum)
    end

    # On top of enabled?, so turning on the buckets for an organization does not also add a second
    # evaluation lane to its alerts.
    def alerts_enabled?(organization)
      return false unless ActiveModel::Type::Boolean.new.cast(ENV["LAGO_REALTIME_USAGE_ALERTS_ENABLED"])

      enabled?(organization) && organization.feature_flag_enabled?(:realtime_usage_alerts)
    end

    # Served from the snapshot of the previous period plus the buckets of the window, rather than
    # from the window alone.
    def recurring_charge?(charge)
      charge.billable_metric.recurring?
    end

    def floor_to_bucket(time)
      Time.zone.at(time.to_i - (time.to_i % BUCKET_DURATION.to_i))
    end

    # A bucket is summed whole, so an end inside one widens to the wall after it rather than
    # cutting the bucket.
    def ceil_to_bucket(time)
      floor = floor_to_bucket(time)

      (floor == time) ? floor : floor + BUCKET_DURATION
    end

    # Events processed before the pipeline knew the subscription, or one of its charges, are missing
    # from its buckets: they are complete from this bucket wall on. A plan override or a charge added
    # later shows in the charge's created_at. Filter edits only move events between buckets of a charge,
    # the drift the buckets accept.
    def buckets_complete_from(subscription, charges)
      start_recorded_at = subscription.start_recorded_at || unrecorded_start_written_at(subscription)
      changed_at = [start_recorded_at, *charges.map(&:created_at)].max

      ceil_to_bucket(changed_at + DIMENSION_CHANGE_MARGIN)
    end

    def supported_charge?(charge)
      unsupported_reason(charge).nil?
    end

    def unsupported_reason(charge)
      billable_metric = charge.billable_metric

      reason = pricing_unsupported_reason(charge)
      return reason if reason
      # Within the supported aggregation types, only sum_agg can be recurring. The metric's
      # organization is the one usage callers preload.
      return "recurring_metric" if billable_metric.recurring? && !recurring_sum_enabled?(billable_metric.organization)

      nil
    end

    def supported_billing_segment?(metered_item)
      billing_segment_unsupported_reason(metered_item).nil?
    end

    # The product buckets hold no snapshot to complete a recurring sum with, so a recurring metric
    # always reads its events. The model and the timing come from the segment's card.
    def billing_segment_unsupported_reason(metered_item)
      pricing_unsupported_reason(metered_item) || ("recurring_metric" if metered_item.billable_metric.recurring?)
    end

    # Buckets written before a charge accepted a target wallet hold no wallet code, so their usage
    # would be debited from the wrong wallet. Nothing records that switch, so any edit counts.
    def wallet_charge_changed_since?(charge, datetime)
      charge.accepts_target_wallet && charge.updated_at > datetime
    end

    private

    # A start up to a second after the creation was written with the row, as in almost every
    # subscription; a later one was written by its activation.
    def unrecorded_start_written_at(subscription)
      started_at = subscription.started_at

      if started_at.nil? || started_at <= subscription.created_at + 1.second
        subscription.created_at
      else
        started_at + UNRECORDED_START_DELAY
      end
    end

    # Shared by a charge and a billing segment's metered item, which both answer these.
    def pricing_unsupported_reason(pricing)
      return "unsupported_charge_model" unless SUPPORTED_CHARGE_MODELS.include?(pricing.charge_model)
      return "unsupported_aggregation_type" unless SUPPORTED_AGGREGATION_TYPES.include?(pricing.billable_metric.aggregation_type)
      return "pay_in_advance" if pricing.pay_in_advance?

      "prorated" if pricing.prorated?
    end
  end
end
