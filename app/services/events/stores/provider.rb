# frozen_string_literal: true

module Events
  module Stores
    class Provider
      # `incremental_charge_cache` lets the single scan keep the rows of past events between
      # computations (see ChargeFiltersScan::IncrementalCache). Only current usage asks for it:
      # an invoice reads its events once.
      # `billing_segments` are the metered segments of a contract's current usage, which the product
      # buckets answer in one read.
      def initialize(organization:, billing_context:, serve_current_usage_from_buckets: false,
        boundaries: nil, usage_filters: UsageFilters::NONE, charges: [], incremental_charge_cache: false,
        billing_segments: [])
        @organization = organization
        @billing_context = billing_context
        @serve_current_usage_from_buckets = serve_current_usage_from_buckets
        @boundaries = boundaries
        @usage_filters = usage_filters
        @charges = charges
        @incremental_charge_cache = incremental_charge_cache
        @billing_segments = billing_segments
        @served_product_segment_keys = Set.new
      end

      # The segments a store was built on the product buckets for, which is what the latency metric
      # tags a contract's usage with.
      attr_reader :billing_context, :billing_segments, :served_product_segment_keys

      # `aggregated_filter_ids` are the filters of the charge the caller will aggregate, when it
      # knows them (see ChargeFiltersScan).
      def store_for(metered_item:, boundaries:, filters: {}, aggregated_filter_ids: nil)
        store = store_class.new(
          code: metered_item.billable_metric.code,
          billing_context: store_billing_context(metered_item),
          boundaries:,
          filters:
        )
        if served_from_product_buckets?(metered_item:, boundaries:, filters:)
          segment_key = RealtimeUsage::FetchProductBucketsService.segment_key(metered_item.billing_segment)
          served_product_segment_keys << segment_key
          UsageBucketStore.new(
            store,
            usage_buckets: product_usage_buckets,
            charge_id: segment_key,
            charge_filter_id: metered_item.product_filter&.id || ""
          )
        elsif served_from_buckets?(metered_item:, boundaries:, filters:)
          recurring = RealtimeUsage.recurring_charge?(metered_item.charge)
          if recurring
            # A recurring charge falls back to events per snapshot period, through the same scan as today.
            scan = charge_filters_scan(metered_item:, filters:, aggregated_filter_ids:)
            store = ChargeFiltersScanStore.new(store, scan:) if scan
            late_events_scan = scan || late_events_scan(metered_item:, filters:, aggregated_filter_ids:)
          end

          UsageBucketStore.new(
            store,
            usage_buckets:,
            charge_id: metered_item.charge.id,
            charge_filter_id: filters[:charge_filter]&.id || "", # clickhouse stores an empty string instead of nil
            recurring:,
            charges_from_datetime: boundaries[:from_datetime],
            late_events_scan:
          )
        elsif (scan = charge_filters_scan(metered_item:, filters:, aggregated_filter_ids:))
          ChargeFiltersScanStore.new(store, scan:)
        else
          store
        end
      end

      # Callers ask this before building anything, so it must stay free of queries and per-charge work.
      def may_precompute?
        return @may_precompute if defined?(@may_precompute)

        @may_precompute = serve_current_usage_from_buckets &&
          whole_charge_read? &&
          RealtimeUsage.enabled?(organization) &&
          RealtimeUsage.covers?(organization, boundaries&.charges_from_datetime) &&
          !product_events?
      end

      # Every gate a charge can be ruled out by before an aggregator and a store exist, so that
      # a charge the buckets cannot answer costs nothing to skip. The parity task skips the
      # recurring refusal to ask it last, so a refused charge is counted under one reason.
      def may_precompute_charge?(metered_item:, boundaries:, refuse_recurring: true)
        # A billing segment is priced from its product rather than from the optional legacy charge
        # that product may carry, so it reads the product buckets rather than the charge ones.
        return may_precompute_billing_segment?(metered_item:, boundaries:) if metered_item.billing_segment
        return false unless may_precompute?

        charge = metered_item.charge
        return false if charge.nil?
        return false if boundaries[:max_timestamp].present?
        return false unless same_window_as_prefetch?(boundaries)
        return false if wallet_charge_changed_in_window?(charge)
        return false unless RealtimeUsage.supported_charge?(charge)

        !refuse_recurring || !RealtimeUsage.recurring_charge?(charge) || recurring_refusal_reason(metered_item).nil?
      end

      # Why the buckets can never complete the snapshot of a recurring charge: they only add the
      # window to a snapshot of this subscription, and a dynamic charge also reads its precise
      # amounts over the whole history.
      def recurring_refusal_reason(metered_item)
        return "dynamic" if metered_item.charge.dynamic?
        return "no_snapshot_read" unless RecurringAggregationSnapshot.readable?(metered_item:, billing_context:)

        "has_predecessor" if billing_context.previous_subscription_id?
      end

      # Charge-wide counterpart of `served_from_buckets?`: true only when every pricing bucket of
      # the charge will be served.
      def serves_whole_charge_from_buckets?(metered_item:, boundaries:, refuse_recurring: true)
        return false if requested_presentation_by(metered_item).present?

        served_from_buckets?(metered_item:, boundaries:, refuse_recurring:)
      end

      # Billing segment counterpart of `serves_whole_charge_from_buckets?`, for the parity comparison.
      def serves_billing_segment_from_buckets?(metered_item:, boundaries:)
        return false if metered_item.presentation_group_keys_values.present?

        served_from_product_buckets?(metered_item:, boundaries:, filters: {})
      end

      # The charge filters the buckets hold usage for, the default bucket being nil as in the
      # events store. Only meaningful for a charge `serves_whole_charge_from_buckets?` accepted.
      def precomputed_filter_ids(charge_id:)
        usage_buckets&.charge_filter_ids_for(charge_id:)&.map(&:presence) || []
      end

      def store_class
        @store_class ||= Events::Stores::StoreFactory.store_class(organization:)
      end

      private

      attr_reader :organization, :serve_current_usage_from_buckets, :boundaries, :usage_filters, :charges,
        :incremental_charge_cache

      # The bucket read is shared by the contract, but each segment's event store uses the card's calendar.
      def store_billing_context(metered_item)
        segment = metered_item.billing_segment
        if segment && billing_segments.any?
          Billing::Context.from(contract: billing_context.contract, timezone: segment.billing_timezone)
        else
          billing_context
        end
      end

      # As for a charge, the read is asked last. A segment the read refused, or holding an event
      # after the instant priced (sent with a future timestamp), reads its events.
      def served_from_product_buckets?(metered_item:, boundaries:, filters:)
        return false unless metered_item.billing_segment
        return false unless may_precompute_billing_segment?(metered_item:, boundaries:)
        return false unless filters[:grouped_by_values].blank? &&
          filters[:event].blank? &&
          filters[:presentation_by].blank?

        key = RealtimeUsage::FetchProductBucketsService.segment_key(metered_item.billing_segment)
        return false unless product_buckets_result&.served_segment_keys&.include?(key)

        last_event_at = product_usage_buckets.last_event_at_for(charge_id: key, charge_filter_id: metered_item.product_filter&.id || "")
        last_event_at.nil? || boundaries[:max_timestamp].nil? || last_event_at <= boundaries[:max_timestamp]
      end

      # Free of queries, as `may_precompute?`. The window must be the segment's own: the read covers
      # exactly the segments the caller passed.
      def may_precompute_billing_segment?(metered_item:, boundaries:)
        return false unless may_precompute_products?

        segment = metered_item.billing_segment
        return false unless billing_segments.include?(segment)
        return false unless boundaries[:from_datetime] == segment.started_at && boundaries[:to_datetime] == segment.ended_at
        return false unless RealtimeUsage.covers?(organization, segment.started_at)

        RealtimeUsage.supported_billing_segment?(metered_item)
      end

      # The product buckets are written from the product events, so only an organization on the
      # product events pipeline has any.
      def may_precompute_products?
        return @may_precompute_products if defined?(@may_precompute_products)

        @may_precompute_products = serve_current_usage_from_buckets &&
          billing_segments.any? &&
          whole_charge_read? &&
          RealtimeUsage.enabled?(organization) &&
          product_events?
      end

      # `call` rather than `call!`, as for the charge buckets: a failed read falls back to the events.
      def product_buckets_result
        return @product_buckets_result if defined?(@product_buckets_result)

        fetch = RealtimeUsage::FetchProductBucketsService.call(contract: billing_context.contract, billing_segments:)
        # As for a charge: under the parity gate, the silent fallback would compare the events with themselves.
        fetch.raise_if_error! if RealtimeUsage.forced_gate?

        @product_buckets_result = fetch.success? ? fetch : nil
      end

      def product_usage_buckets
        product_buckets_result&.usage_buckets
      end

      # A full usage window opens on `subscription.started_at`, which `same_window_as_prefetch?`
      # cannot tell apart from a first billing period.
      def whole_charge_read?
        !usage_filters.full_usage && usage_filters.filter_by_group.blank?
      end

      def served_from_buckets?(metered_item:, boundaries:, filters: {}, refuse_recurring: true)
        return false if metered_item.billing_segment
        return false unless may_precompute_charge?(metered_item:, boundaries:, refuse_recurring:)
        return false unless filters[:grouped_by_values].blank? &&
          filters[:event].blank? &&
          filters[:presentation_by].blank?

        # Asked last so the ClickHouse read is skipped when no charge of the plan could use it.
        # An empty set is no proof the pipeline wrote this window, so it falls back to the events
        # store rather than serving a zero a lagging pipeline cannot be told apart from.
        # A recurring charge takes it as zero: most are polled without a new event.
        if RealtimeUsage.recurring_charge?(metered_item.charge)
          !usage_buckets.nil?
        else
          usage_buckets.present?
        end
      end

      # The breakdown Fees::ChargeService will ask each pricing bucket for, which reads events. A
      # caller wanting none, like the wallet refresh, narrows it to nothing.
      def requested_presentation_by(metered_item)
        values = metered_item.presentation_group_keys_values
        return values if values.blank?

        values & (usage_filters.filter_by_presentation || values)
      end

      # One scan per charge, shared by the stores of all its filters so that the first one to
      # aggregate reads the events for every other. The incremental charge cache lives in the scan,
      # so it takes every count, sum, max and latest charge, with or without filters.
      def charge_filters_scan(metered_item:, filters:, aggregated_filter_ids:)
        return unless scan_available?
        return unless incremental_charge_cache || charge_filters_single_scan?
        return if metered_item.billing_segment
        # A pay-in-advance event and its group narrow the store to themselves.
        return unless filters[:event].blank? && filters[:grouped_by_values].blank?

        charge = metered_item.charge
        return if charge.nil?
        # The stores of a charge with filters always name theirs, the default bucket included.
        return if filters[:charge_filter].nil? && charge.filters.any?

        # A charge the scan cannot answer is remembered too: telling costs a count of its filters.
        @charge_filters_scans ||= {}
        key = [charge.id, aggregated_filter_ids]
        return @charge_filters_scans[key] if @charge_filters_scans.key?(key)

        @charge_filters_scans[key] = if ChargeFiltersScan.supported_charge?(charge, incremental: incremental_charge_cache)
          ChargeFiltersScan.new(
            charge:,
            filter_ids: aggregated_filter_ids,
            incremental: incremental_cache(charge),
            pregrouped: organization.feature_flag_enabled?(:charge_filters_pregrouped_scan)
          )
        end
      end

      # Every recurring read the buckets serve asks each filter's store for its late events. When the charge has no
      # scan to aggregate its filters, it still gets one that only reads those, so that the filters share one read.
      def late_events_scan(metered_item:, filters:, aggregated_filter_ids:)
        return unless scan_available?
        return unless filters[:event].blank? && filters[:grouped_by_values].blank?

        charge = metered_item.charge
        return if filters[:charge_filter].nil? && charge.filters.any?

        @late_events_scans ||= {}
        @late_events_scans[[charge.id, aggregated_filter_ids]] ||=
          ChargeFiltersScan.new(charge:, filter_ids: aggregated_filter_ids)
      end

      def incremental_cache(charge)
        subscription = billing_context.subscription
        return if !incremental_charge_cache || subscription.nil?

        ChargeFiltersScan::IncrementalCache.new(subscription:, charge:)
      end

      # The override belongs to the ClickHouse migration comparison, which has to keep comparing
      # the stores themselves.
      def scan_available?
        return @scan_available if defined?(@scan_available)

        @scan_available = Events::Stores::StoreFactory.override.nil? &&
          store_class == Events::Stores::ClickhouseStore &&
          !product_events?
      end

      # The usage buckets and the scan's incremental cache are built from events_enriched, which
      # the product events pipeline does not write to: its organizations read the plain store.
      def product_events?
        return @product_events if defined?(@product_events)

        @product_events = organization.product_events_pipeline?
      end

      def charge_filters_single_scan?
        return @charge_filters_single_scan if defined?(@charge_filters_single_scan)

        @charge_filters_single_scan = organization.feature_flag_enabled?(:charge_filters_single_scan)
      end

      def wallet_charge_changed_in_window?(charge)
        RealtimeUsage.wallet_charge_changed_since?(charge, boundaries.charges_from_datetime)
      end

      def same_window_as_prefetch?(window)
        return false if boundaries.nil?

        window[:from_datetime] == boundaries.charges_from_datetime &&
          window[:to_datetime] == boundaries.charges_to_datetime
      end

      # `call` rather than `call!`: an unreachable ClickHouse has to make current usage slow,
      # not broken. A nil set falls back to the events store.
      def usage_buckets
        return @usage_buckets if defined?(@usage_buckets)

        @usage_buckets = if serve_current_usage_from_buckets && bucket_charges.any?
          fetch = RealtimeUsage::FetchBucketsService
            .call(subscription: billing_context.subscription, boundaries:, charges: bucket_charges)

          # Only the parity comparison opens the gate, and there the silent fallback would have it
          # compare the events store with itself and report a match it never established.
          fetch.raise_if_error! if RealtimeUsage.forced_gate?

          fetch.usage_buckets
        end
      end

      # The charges the buckets could answer. A plan whose charges are all recurring, prorated or
      # pay-in-advance pays no bucket read at all, and the ones left scope that read to the
      # table's `organization_id, subscription_id, charge_id` prefix.
      def bucket_charges
        @bucket_charges ||= charges.select { RealtimeUsage.supported_charge?(it) }
      end
    end
  end
end
