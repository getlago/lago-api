# frozen_string_literal: true

module RealtimeUsage
  # Computes the current usage of one contract twice, once served from the product usage buckets
  # and once from the product events, and compares them per (segment, product filter, group). Both
  # runs share one timestamp and the values are compared exactly: a tolerance would hide the
  # precision bugs this exists to find.
  #
  # Only the segments the provider serves from the buckets are compared: any other one reads the
  # events on both runs and would compare them with themselves.
  class CompareContractUsageService < BaseService
    Result = BaseResult[:rows, :differences, :eligible_segments_count, :served_segments_count, :rechecked]

    # The pipeline writes a bucket a few seconds after the events store has the event: a difference
    # is compared once more after this, so an event landing during the run is not reported.
    RECHECK_DELAY = 5.seconds

    Totals = Data.define(:units, :amount_cents, :events_count)
    EMPTY_TOTALS = Totals.new(units: BigDecimal(0), amount_cents: 0, events_count: 0)

    Row = Data.define(
      :contract_rate_card_id,
      :segment_started_at,
      :product_filter_id,
      :grouped_by,
      :bucket_units,
      :events_units,
      :bucket_amount_cents,
      :events_amount_cents,
      :bucket_events_count,
      :events_events_count
    ) do
      def different?
        bucket_units != events_units || bucket_amount_cents != events_amount_cents || bucket_events_count != events_events_count
      end
    end

    def initialize(contract:, timestamp: Time.current)
      @contract = contract
      @timestamp = timestamp

      super
    end

    def call
      result.rechecked = false
      compare
      if result.differences.any?
        sleep(RECHECK_DELAY)
        result.rechecked = true
        compare
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e.result.error)
    end

    private

    attr_reader :contract, :timestamp

    def compare
      result.rows = []
      result.differences = []

      # A bucket read failing under the forced gate raises rather than falling back to the events,
      # so a usage the buckets did not serve never reaches the comparison.
      bucket_usage = RealtimeUsage.with_forced_gate { compute_usage(use_usage_buckets: true) }
      segments = metered_segments(bucket_usage)
      eligible = segments.select { RealtimeUsage.supported_billing_segment?(metered_item(it)) }
      served_keys = RealtimeUsage.with_forced_gate { served_segment_keys(segments) }
      result.eligible_segments_count = eligible.size
      result.served_segments_count = served_keys.size
      return if served_keys.empty?

      events_usage = compute_usage(use_usage_buckets: false)

      bucket_totals = totals(bucket_usage, served_keys)
      events_totals = totals(events_usage, served_keys)
      result.rows = (bucket_totals.keys | events_totals.keys).map do |key|
        build_row(key, bucket_totals[key] || EMPTY_TOTALS, events_totals[key] || EMPTY_TOTALS)
      end
      result.differences = result.rows.select(&:different?)
    end

    def compute_usage(use_usage_buckets:)
      Contracts::CurrentUsageService.call!(contract:, timestamp:, apply_taxes: false, use_usage_buckets:)
    end

    # The segments Contracts::CurrentUsageService reads usage for.
    def metered_segments(usage)
      usage.rate_card_usages.flat_map(&:segments).map(&:billing_segment).select do |segment|
        segment.contract_rate_card.rate_card.product.metered? && segment.started_at <= timestamp
      end
    end

    # Asks the provider itself, exactly as the usage computation asks it, rather than deducing it
    # from the fees: a segment the provider declined must never be read as a comparison.
    def served_segment_keys(segments)
      provider = Events::Stores::Provider.new(
        organization: contract.organization,
        billing_context: Billing::Context.from(contract:),
        serve_current_usage_from_buckets: true,
        billing_segments: segments
      )

      segments.filter_map do |segment|
        item = metered_item(segment)
        next unless provider.serves_billing_segment_from_buckets?(metered_item: item, boundaries: item.aggregation_boundaries)

        FetchProductBucketsService.segment_key(segment)
      end.to_set
    end

    # The pricing bucket Fees::ChargeService reads for the segment: the card's own filter.
    def metered_item(segment)
      Fees::ChargeService::MeteredItem.from_billing_segment(
        billing_segment: segment,
        product_filter: segment.contract_rate_card.rate_card.product_filter,
        max_timestamp: [timestamp, segment.ended_at].min
      )
    end

    def totals(usage, served_keys)
      usage.rate_card_usages.flat_map(&:segments).each_with_object({}) do |usage_segment, acc|
        segment = usage_segment.billing_segment
        segment_key = FetchProductBucketsService.segment_key(segment)
        next unless served_keys.include?(segment_key)

        usage_segment.fees.each do |fee|
          key = [segment.contract_rate_card_id, segment.started_at, segment.contract_rate_card.rate_card.product_filter_id, fee.grouped_by.presence || {}]
          acc[key] = Totals.new(units: fee.units, amount_cents: fee.amount_cents, events_count: fee.events_count.to_i)
        end
      end
    end

    def build_row(key, bucket, events)
      contract_rate_card_id, segment_started_at, product_filter_id, grouped_by = key

      Row.new(
        contract_rate_card_id:,
        segment_started_at:,
        product_filter_id:,
        grouped_by:,
        bucket_units: bucket.units,
        events_units: events.units,
        bucket_amount_cents: bucket.amount_cents,
        events_amount_cents: events.amount_cents,
        bucket_events_count: bucket.events_count,
        events_events_count: events.events_count
      )
    end
  end
end
