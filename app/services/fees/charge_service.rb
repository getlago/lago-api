# frozen_string_literal: true

module Fees
  class ChargeService < BaseService
    Result = BaseResult[:fees, :cached_aggregations]

    def initialize(
      invoice:,
      metered_item:,
      billing_context:,
      cycle_usage_tracker: BillingSegments::EMPTY_CYCLE_USAGE_TRACKER,
      cache_middleware: nil,
      filtered_aggregations: nil,
      provider: nil,
      options: nil,
      plan: nil,
      customer: nil
    )
      @invoice = invoice
      @metered_item = metered_item
      @billing_context = billing_context
      @provider = provider
      @options = options || Options.default
      @plan = plan
      @customer = customer

      validate!

      @cycle_usage_tracker = cycle_usage_tracker
      @cache_middleware = if metered_item.billing_segment
        nil
      else
        cache_middleware || Subscriptions::ChargeCacheMiddleware.new(
          subscription:,
          charge: metered_item.charge,
          to_datetime: metered_item.boundaries.charges_to_datetime,
          cache: false
        )
      end
      @filtered_aggregations = filtered_aggregations

      super(nil)
    end

    def call
      return result if !options.current_usage? && !options.snapshot_backfill? && already_billed?

      init_metered_items_fees
      return result if options.current_usage?
      return result unless result.success?
      return result if aggregate_only?(metered_item)

      if options.snapshot_backfill?
        persist_recurring_snapshots
        return result
      end

      if invoice.nil? || !invoice.progressive_billing?
        init_true_up_fee
      end

      return result unless result.success?

      ActiveRecord::Base.transaction do
        result.fees.reject! { |f| !should_persist_fee?(f, result.fees) }
        next if options.invoice_preview?

        result.fees.each do |fee|
          fee.save!

          next unless invoice&.draft? && fee.true_up_parent_fee.nil? && adjusted_fee(
            charge_filter: fee.charge_filter,
            grouped_by: fee.grouped_by
          )

          adjusted_fee(charge_filter: fee.charge_filter, grouped_by: fee.grouped_by).update!(fee:)
        end

        persist_recurring_snapshots
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    end

    private

    attr_reader :invoice, :metered_item, :billing_context, :cache_middleware, :filtered_aggregations, :options, :plan, :customer

    delegate :subscription, to: :billing_context

    def init_metered_items_fees
      result.fees = []

      metered_item.pricing_buckets.each do |item|
        init_fees(selected_metered_item: item)

        return result unless result.success?
      end
    end

    def init_fees(selected_metered_item:)
      if skip_unused_filter?(selected_metered_item)
        fees = []
      else
        fees = compute_fees_with_cache(selected_metered_item:)
        # NOTE: nil means the aggregation or the charge model failed, result carries the error
        return if fees.nil?
      end

      if fees.empty? && skip_caching_of_non_persistable_fee? && !aggregate_only?(selected_metered_item)
        fees = hydrate_non_persistable_fees(selected_metered_item:)
      end

      # Preserve preloaded associations on all fees (including cached ones) to avoid N+1 queries
      if persists_fees?
        organization = billing_context.organization
        billing_entity = billing_context.applicable_billing_entity
      end
      fees.each do |fee|
        fee.association(:billable_metric).target = selected_metered_item.billable_metric
        # Saving validates both records: without them, each fee keeps its own copy until the commit.
        if persists_fees?
          fee.association(:organization).target = organization if organization.id == fee.organization_id
          fee.association(:billing_entity).target = billing_entity if billing_entity&.id == fee.billing_entity_id
        end
        if selected_metered_item.filter_id
          fee.association(selected_metered_item.filter_association).target = selected_metered_item.selected_filter
        end
        unless selected_metered_item.billing_segment
          fee.association(:charge).target = selected_metered_item.charge
        end
      end

      result.fees.concat(fees.compact)
    end

    # NOTE: When the billing period pre-filtering (Events::BillingPeriodFilterService) reports
    #       that no event matches this filter in the period, the fee can only have zero units.
    #       The cache round-trip and the bypassed aggregation are skipped and the zero-units fee
    #       is hydrated in memory instead. Scoped to current usage: on invoicing, adjusted fees
    #       on draft invoices can target filters without any usage.
    #       Recurring metrics always aggregate as usage carries over from previous periods.
    #       A charge served from the usage buckets is pre-filtered from those same buckets rather
    #       than from the events store, so the list cannot lag the units it gates.
    def skip_unused_filter?(selected_metered_item)
      return false unless options.current_usage?
      return false if filtered_aggregations.nil?
      return false if selected_metered_item.billable_metric.recurring?

      !filtered_aggregations.include?(selected_metered_item.filter_id)
    end

    def compute_fees_with_cache(selected_metered_item:)
      if cache_middleware
        cache_middleware.call(
          charge_filter: selected_metered_item.charge_filter,
          # Precomputed usage is already fresh, caching it would put back the staleness it removes.
          bypass: precomputed?(selected_metered_item:)
        ) do
          fees = compute_fees(selected_metered_item:)
          if fees.nil?
            return
          end
          fees
        end
      else
        compute_fees(selected_metered_item:)
      end
    end

    def compute_fees(selected_metered_item:)
      watermark = recurring_watermark(selected_metered_item)
      aggregation_result = aggregator(selected_metered_item:).aggregate(
        options: selected_metered_item.aggregation_options(current_usage: options.current_usage?).merge(recurring_watermark: watermark),
        cycle_usage_tracker: @cycle_usage_tracker
      )

      unless aggregation_result.success?
        result.fail_with_error!(aggregation_result.error)
        return
      end
      return [] if aggregate_only?(selected_metered_item)

      charge_model_result = apply_charge_model(aggregation_result:, selected_metered_item:)
      unless charge_model_result.success?
        result.fail_with_error!(charge_model_result.error)
        return
      end

      breakdowns_by_group = breakdowns_by_grouped_by(aggregation_result.breakdowns, charge_model_result)

      if selected_metered_item.billable_metric.recurring?
        recurring_breakdowns_by_group = breakdowns_by_grouped_by(
          aggregation_result.recurring_breakdowns || aggregation_result.breakdowns,
          charge_model_result
        )
        persist_recurring_value(
          aggregation_result.aggregations || [aggregation_result],
          selected_metered_item,
          recurring_breakdowns_by_group
        )
        collect_recurring_snapshot(
          aggregation_result.aggregations || [aggregation_result],
          selected_metered_item,
          recurring_breakdowns_by_group
        )
      end

      charge_fees = fees_from_charge_model_result(
        charge_model_result,
        selected_metered_item:,
        breakdowns_by_group:
      )

      # Rebuilding a zero fee would lose its opening debt and charge the zero-unit flat fee.
      if selected_metered_item.billing_segment && (aggregation_result.aggregations || [aggregation_result]).any? { |group| group.carryover_units&.negative? }
        charge_fees
      else
        filter_non_persistable_fees_for_caching(charge_fees)
      end
    end

    def aggregate_only?(item) = @cycle_usage_tracker.aggregate_only?(item.billing_segment)

    def skip_caching_of_non_persistable_fee?
      options.current_usage?
    end

    def hydrate_non_persistable_fees(selected_metered_item:)
      zero_aggregation = aggregator(selected_metered_item:).empty_results

      charge_model_result = ChargeModels::Factory.new_instance(
        pricing_structure: selected_metered_item.pricing_structure,
        aggregation_result: zero_aggregation,
        period_ratio: selected_metered_item.elapsed_period_ratio
      ).apply

      fees_from_charge_model_result(charge_model_result, selected_metered_item:, breakdowns_by_group: {})
    end

    def fees_from_charge_model_result(charge_model_result, selected_metered_item:, breakdowns_by_group:)
      charge_model_result.grouped_results.map do |amount_result|
        # TODO: check if this is still needed as we now skip certain zero units fees
        if options.current_usage? && selected_metered_item.selected_filter && amount_result.units.zero? && !options.with_zero_units_filters
          next
        end

        adjusted = applicable_adjusted_fee(amount_result:, selected_metered_item:)
        fee = init_fee(amount_result, selected_metered_item:, adjusted:)
        next if fee.nil?

        if adjusted.nil? || amount_result.units == fee.units
          build_breakdowns_for_fee(fee:, breakdowns_by_group:)
        end

        fee
      end.compact
    end

    def applicable_adjusted_fee(amount_result:, selected_metered_item:)
      return nil if options.current_usage?
      return nil unless invoice&.draft?

      adjusted = adjusted_fee(charge_filter: selected_metered_item.charge_filter, grouped_by: amount_result.grouped_by)
      return nil if adjusted.nil? || adjusted.adjusted_display_name?

      adjusted
    end

    def build_breakdowns_for_fee(fee:, breakdowns_by_group:)
      grouped_by = fee.grouped_by

      (breakdowns_by_group[grouped_by] || []).map do |breakdown|
        fee.presentation_breakdowns.build(
          presentation_by: breakdown[:groups],
          units: breakdown[:value],
          organization_id: metered_item.organization_id
        )
      end
    end

    def breakdowns_by_grouped_by(breakdowns, charge_model_result)
      charge_model_result.grouped_results.each_with_object({}) do |grouped_result, memo|
        grouped_by = grouped_result.grouped_by || {}
        next if memo.key?(grouped_by)

        grouped_by_keys = grouped_by.keys
        memo[grouped_by] = Array(breakdowns)
          .lazy
          .select { |b| b[:groups].slice(*grouped_by_keys) == grouped_by }
          .map { |b| {groups: b[:groups].except(*grouped_by_keys), value: b[:value]} }
          .to_a
      end
    end

    def filter_non_persistable_fees_for_caching(charge_fees)
      return charge_fees unless skip_caching_of_non_persistable_fee?

      charge_fees.filter { |f| should_persist_fee?(f, charge_fees) }
    end

    def init_fee(amount_result, selected_metered_item:, adjusted:)
      # NOTE: Build fee for case when there is adjusted fee and units or amount has been adjusted (see applicable_adjusted_fee method).
      # Base fee creation flow handles case when only name has been adjusted
      if adjusted
        adjustement_result = Fees::InitFromAdjustedChargeFeeService.call(
          adjusted_fee: adjusted,
          boundaries: selected_metered_item.boundaries,
          properties: selected_metered_item.properties
        )
        unless adjustement_result.success?
          result.fail_with_error!(adjustement_result.error)
          return nil
        end

        return adjustement_result.fee
      end

      amount = Fees::AmountsService.call(
        currency: selected_metered_item.currency,
        charge_model_result: amount_result,
        applied_pricing_unit: Fees::AmountsService::AppliedPricingUnit.from_applied_pricing_unit(selected_metered_item.applied_pricing_unit)
      ).amount

      # Prevent trying to create a fee with negative units or amount.
      if amount_result.units.negative? || amount_result.amount.negative?
        amount_result.full_units_number = amount_result.units = BigDecimal(0)
      end

      units = if options.current_usage? && (selected_metered_item.pay_in_advance? || selected_metered_item.prorated?)
        amount_result.current_usage_units
      elsif selected_metered_item.prorated?
        amount_result.full_units_number.nil? ? amount_result.units : amount_result.full_units_number
      else
        amount_result.units
      end

      new_fee = Fee.new(
        invoice:,
        organization_id: billing_context.organization_id,
        billing_entity_id: billing_context.applicable_billing_entity_id,
        subscription:,
        contract: selected_metered_item.contract,
        contract_rate_card: selected_metered_item.contract_rate_card,
        # A segment's product can have an optional legacy charge (including discarded charges).
        # TODO: Decide whether to assign that charge here; segment-backed fees currently receive nil.
        charge: selected_metered_item.billing_segment ? nil : selected_metered_item.charge,
        amount_cents: amount.amount_cents,
        precise_amount_cents: amount.precise_amount_cents,
        unit_amount_cents: amount.unit_amount_cents,
        precise_unit_amount: amount.precise_unit_amount,
        pricing_unit_usage: amount.pricing_unit_usage,
        amount_currency: selected_metered_item.currency,
        fee_type: selected_metered_item.fee_type,
        invoiceable: selected_metered_item.invoiceable,
        rate_card_rate: selected_metered_item.rate_card_rate,
        rate_override: selected_metered_item.rate_override,
        product_filter: selected_metered_item.product_filter,
        units:,
        total_aggregated_units: amount_result.total_aggregated_units || units,
        properties: selected_metered_item.filtered_for_charge_boundaries,
        events_count: amount_result.count,
        payment_status: :pending,
        taxes_amount_cents: 0,
        taxes_precise_amount_cents: 0.to_d,
        amount_details: amount_result.amount_details,
        grouped_by: amount_result.grouped_by || {},
        charge_filter: selected_metered_item.charge_filter&.persisted? ? selected_metered_item.charge_filter : nil
      )

      if selected_metered_item.billing_segment || !selected_metered_item.invoiceable?
        new_fee.pay_in_advance = selected_metered_item.pay_in_advance?
      end

      if !options.current_usage? && (adjusted = adjusted_fee(charge_filter: selected_metered_item.charge_filter, grouped_by: amount_result.grouped_by))&.adjusted_display_name?
        new_fee.invoice_display_name = adjusted.invoice_display_name
      end

      if options.apply_taxes
        taxes_result = Fees::ApplyTaxesService.call(fee: new_fee, plan:, customer:)
        taxes_result.raise_if_error!
      end

      new_fee
    end

    def persists_fees?
      !(options.current_usage? || options.invoice_preview? || options.snapshot_backfill?)
    end

    def should_persist_fee?(fee, fees)
      return true if options.recurring?
      return true if fee.units != 0 || fee.amount_cents != 0 || fee.events_count != 0
      return true if adjusted_fee(charge_filter: fee.charge_filter, grouped_by: fee.grouped_by).present?
      return true if fee.true_up_parent_fee.present?

      fees.any? { |f| f.true_up_parent_fee == fee }
    end

    def adjusted_fee(charge_filter:, grouped_by:)
      # TODO: Support adjusted product fees using contract and product/filter identity.
      # AdjustedFee currently depends on subscription_id and has no contract_id.
      return if metered_item.billing_segment
      return if options.skip_adjusted_fees
      @adjusted_fee ||= {}

      key = [
        charge_filter&.id,
        (grouped_by || {}).map do |k, v|
          "#{k}-#{v}"
        end.sort.join("|")
      ].compact.join("|")
      key = "default" if key.blank?

      return @adjusted_fee[key] if @adjusted_fee.key?(key)

      scope = AdjustedFee
        .where(invoice:, subscription_id: billing_context.subscription_id, charge: metered_item.charge, charge_filter:, fee_type: :charge)
        .where("(properties->>'charges_from_datetime')::timestamptz = ?", metered_item.boundaries.charges_from_datetime&.iso8601(3))
        .where("(properties->>'charges_to_datetime')::timestamptz = ?", metered_item.boundaries.charges_to_datetime&.iso8601(3))

      scope = if grouped_by.present?
        scope.where(grouped_by:)
      else
        scope.where(grouped_by: {})
      end

      @adjusted_fee[key] = scope.first
    end

    def init_true_up_fee
      fee = result.fees.find do |f|
        if metered_item.billing_segment
          f.product_filter_id == metered_item.true_up_filter_id
        else
          f.charge_filter_id == metered_item.true_up_filter_id
        end
      end

      if metered_item.applied_pricing_unit
        used_amount_cents = result.fees.map(&:pricing_unit_usage).sum(&:amount_cents)
        used_precise_amount_cents = result.fees.map(&:pricing_unit_usage).sum(&:precise_amount_cents)
      else
        used_amount_cents = result.fees.sum(&:amount_cents)
        used_precise_amount_cents = result.fees.sum(&:precise_amount_cents)
      end

      true_up_fee = Fees::CreateTrueUpService.call(
        fee:, used_amount_cents:, used_precise_amount_cents:, billing_segment: metered_item.billing_segment
      ).true_up_fee
      result.fees << true_up_fee if true_up_fee
    end

    def apply_charge_model(aggregation_result:, selected_metered_item:)
      ChargeModels::Factory.new_instance(
        pricing_structure: selected_metered_item.pricing_structure,
        aggregation_result:,
        period_ratio: selected_metered_item.elapsed_period_ratio
      ).apply
    end

    def already_billed?
      if metered_item.billing_segment
        already_billed_segment?
      else
        already_billed_charge?
      end
    end

    def already_billed_segment?
      return false if options.invoice_preview?

      fees = if invoice
        invoice.fees
      else
        Fee.where(invoice_id: nil, contract_id: metered_item.billing_segment.contract_id)
      end

      existing_fees = fees.matching_contract_period(
        contract_rate_card_id: metered_item.billing_segment.contract_rate_card_id,
        from_datetime: metered_item.boundaries.charges_from_datetime,
        to_datetime: metered_item.boundaries.charges_to_datetime
      ).to_a

      return false if existing_fees.empty?

      result.fees = existing_fees
      true
    end

    def already_billed_charge?
      existing_fees = if invoice
        invoice.fees.where(charge_id: metered_item.charge.id, subscription_id: billing_context.subscription_id)
      else
        Fee.where(
          charge_id: metered_item.charge.id,
          subscription_id: billing_context.subscription_id,
          invoice_id: nil,
          pay_in_advance_event_id: nil
        ).where(
          "(properties->>'charges_from_datetime')::timestamptz = ?", metered_item.boundaries.charges_from_datetime&.iso8601(3)
        ).where(
          "(properties->>'charges_to_datetime')::timestamptz = ?", metered_item.boundaries.charges_to_datetime&.iso8601(3)
        )
      end

      return false if existing_fees.blank?

      result.fees = existing_fees
      true
    end

    # The provider is asked first, down to the per-charge gates: building the aggregator and its
    # store is wasted work for a charge the buckets could never answer, and this runs before the
    # charge cache is even read.
    def precomputed?(selected_metered_item:)
      return false unless provider.may_precompute_charge?(
        metered_item: selected_metered_item,
        boundaries: selected_metered_item.aggregation_boundaries
      )

      aggregator(selected_metered_item:).precomputed?
    end

    # One instance per pricing bucket, shared by the cache bypass, the aggregation and the
    # zero-units hydration, so the three cannot disagree on where the units come from.
    def aggregator(selected_metered_item:)
      @aggregators ||= {}
      @aggregators[selected_metered_item] ||= build_aggregator(selected_metered_item)
    end

    def build_aggregator(selected_metered_item)
      aggregate = true
      aggregate = filtered_aggregations.include?(selected_metered_item.filter_id) unless filtered_aggregations.nil?

      BillableMetrics::AggregationFactory.new_instance(
        metered_item: selected_metered_item,
        current_usage: options.current_usage?,
        billing_context:,
        provider:,
        boundaries: selected_metered_item.aggregation_boundaries,
        filters: aggregation_filters(selected_metered_item:, bypass_aggregation: !aggregate),
        bypass_aggregation: !aggregate,
        aggregated_filter_ids: aggregated_filter_ids(selected_metered_item),
        initial_snapshots: recurring_initial_snapshots(selected_metered_item)
      )
    end

    # The filters whose aggregation is not bypassed, which the events store reads together when it
    # can. A recurring metric aggregates every filter, its usage carrying over from previous periods.
    def aggregated_filter_ids(selected_metered_item)
      return if filtered_aggregations.nil?
      return if selected_metered_item.billable_metric.recurring?

      filtered_aggregations
    end

    # Callers that run one provider for the whole computation pass theirs; the others get one
    # scoped to this single charge.
    def provider
      @provider ||= Events::Stores::Provider.new(
        organization: billing_context.organization,
        billing_context:,
        usage_filters: options.usage_filters
      )
    end

    def persist_recurring_value(aggregation_results, selected_metered_item, breakdowns_by_group)
      return if options.current_usage? || options.invoice_preview? || options.advance_renewal? || options.snapshot_backfill?

      # NOTE: Only weighted sum and custom aggregations are setting this value
      return unless aggregation_results.first&.recurring_updated_at

      result.cached_aggregations ||= []

      # NOTE: persist current recurring value for next period
      aggregation_results.each do |aggregation_result|
        grouped_by = aggregation_result.grouped_by || {}

        cache_identity = {
          organization_id: selected_metered_item.organization_id,
          external_subscription_id: billing_context.external_id,
          **selected_metered_item.cached_aggregation_identity,
          grouped_by:,
          timestamp: selected_metered_item.billing_segment&.ended_at || aggregation_result.recurring_updated_at
        }

        cached_aggregation = if selected_metered_item.billing_segment
          CachedAggregation.find_or_initialize_by(**cache_identity, event_transaction_id: nil).tap do |aggregation|
            aggregation.assign_attributes(
              current_aggregation: aggregation_result.total_aggregated_units || aggregation_result.aggregation,
              current_amount: aggregation_result.custom_aggregation&.[](:amount),
              presentation_breakdowns: breakdowns_by_group.fetch(grouped_by, [])
            )
            aggregation.save!
          end
        else
          CachedAggregation.find_or_initialize_by(**cache_identity) do |aggregation|
            aggregation.current_aggregation = aggregation_result.total_aggregated_units || aggregation_result.aggregation
            aggregation.current_amount = aggregation_result.custom_aggregation&.[](:amount)
            aggregation.presentation_breakdowns = breakdowns_by_group.fetch(grouped_by, [])
            aggregation.save!
          end
        end

        result.cached_aggregations << cached_aggregation
      end
    end

    def collect_recurring_snapshot(aggregation_results, selected_metered_item, breakdowns_by_group)
      return unless snapshot_recurring_units?(selected_metered_item)

      # A bucket without recurring_units leaves the charge without snapshots (see persist_recurring_snapshots)
      if aggregation_results.none? { it.recurring_units.nil? }
        # Only weighted sum reads its breakdowns back, and a sum's are not bounded by the watermark
        breakdowns_by_group = {} unless selected_metered_item.billable_metric.weighted_sum_agg?

        filter = selected_metered_item.selected_filter
        results = snapshot_results(aggregation_results, marker: recurring_snapshot_key.bucket_id(filter) == recurring_snapshot_key.marker_bucket_id)

        # A weighted sum has no events count: its read never counts the events of a closed period.
        # Blank group values ("" and " ") are stored as one null group, so their units add up.
        recurring_snapshots << {
          filter:,
          values: results.group_by { it.grouped_by || {} }.map do |grouped_by, group_results|
            {
              grouped_by:,
              units: group_results.sum(&:recurring_units),
              events_count: group_results.sum { it.recurring_events_count || 0 },
              presentation_breakdowns: breakdowns_by_group.fetch(grouped_by, [])
            }
          end
        }
      end
    end

    # Empty groups are not stored, as a charge can have hundreds of filters and groups.
    # The marker bucket keeps one row to mark the period closed, a missing row means a full scan.
    def snapshot_results(aggregation_results, marker:)
      used_results = aggregation_results.reject { it.recurring_units.zero? && it.recurring_events_count.to_i.zero? }

      if used_results.none? && marker
        aggregation_results.first(1)
      else
        used_results
      end
    end

    def recurring_watermark(selected_metered_item)
      if selected_metered_item.billable_metric.recurring? && snapshot_recurring_units?(selected_metered_item)
        # One per charge: the filters share a scan keyed on it (see ChargeFiltersScan#recurring_rows_for)
        @recurring_watermark ||= (Time.current - RecurringAggregationSnapshot::WATERMARK_LAG).floor(3)
      end
    end

    def snapshot_recurring_units?(selected_metered_item)
      return false if options.current_usage? || options.invoice_preview?
      # Units stopped at max_timestamp do not close the period written under its end
      return false if options.advance_renewal? || selected_metered_item.boundaries.max_timestamp
      # A backfill is run by hand on the organizations its caller picked
      return false unless options.snapshot_backfill? || RecurringAggregationSnapshots.write_enabled?(billing_context.organization)

      # A progressive billing invoice stops mid-period, its units do not close the period
      # Only the subscription and the one following it read its snapshots: the invoice deletes them instead
      !invoice&.progressive_billing? && snapshot_eligible?(selected_metered_item) &&
        !subscription&.ended_without_next_subscription? && !final_contract_close?(selected_metered_item)
    end

    # Nothing reads the snapshot of a terminated contract's final close. An earlier period closed late
    # still writes its own, which the next close reads (DeleteTerminatedContractService deletes them all).
    def final_contract_close?(selected_metered_item)
      contract = billing_context.contract

      contract.present? && contract.terminated? &&
        selected_metered_item.boundaries.charges_to_datetime >= BillingSegment.inclusive_end(contract.billing_ends_at)
    end

    def snapshot_eligible?(selected_metered_item)
      RecurringAggregationSnapshot.eligible?(metered_item: selected_metered_item, billing_context:)
    end

    # Fetched once the aggregation reads them: a fee served from the cache or the usage buckets needs none.
    # Usage filtered by group narrows the events read, but snapshots hold every group's units.
    def recurring_initial_snapshots(selected_metered_item)
      return unless RecurringAggregationSnapshot.readable?(metered_item: selected_metered_item, billing_context:)
      return if options.usage_filters.filter_by_group.present?

      lambda do
        arguments = RecurringAggregationSnapshot.fetch_arguments(
          metered_item: selected_metered_item, billing_context:, grouped_by_keys: grouped_by_keys(selected_metered_item:)
        )
        RecurringAggregationSnapshots::FetchService.call!(**arguments, charge_period: recurring_charge_period(arguments))
      end
    end

    # One per key, as the marker and the filter check are the same for all its buckets
    def recurring_charge_period(arguments)
      period_arguments = arguments.slice(:key, :from_datetime, :period_attributes)
      @recurring_charge_periods ||= {}
      @recurring_charge_periods[period_arguments] ||= RecurringAggregationSnapshots::ChargePeriod.new(**period_arguments)
    end

    def recurring_snapshots
      @recurring_snapshots ||= []
    end

    def recurring_snapshot_key
      @recurring_snapshot_key ||= RecurringAggregationSnapshot.key(metered_item:, billing_context:)
    end

    # All buckets or none: the marker of the default bucket stands for every filter of the charge
    def persist_recurring_snapshots
      return if recurring_snapshots.empty? || recurring_snapshots.size != metered_item.pricing_buckets.size

      RecurringAggregationSnapshots::PersistService.call!(
        key: recurring_snapshot_key,
        to_datetime: metered_item.boundaries.charges_to_datetime,
        watermark: @recurring_watermark,
        buckets: recurring_snapshots,
        period_attributes: RecurringAggregationSnapshot.period_attributes(metered_item:)
      )
    end

    def grouped_by_keys(selected_metered_item:)
      grouped_by_keys = selected_metered_item.pricing_group_keys
      grouped_by_keys if grouped_by_keys.present? && !options.usage_filters.skip_grouping
    end

    def aggregation_filters(selected_metered_item:, bypass_aggregation: false)
      # BaseStore reads charge_id; ClickhouseEnrichedStore uses it to select pre-enriched events.
      # Raw Postgres/ClickHouse aggregation uses metric code, billing context, and property filters instead.
      #
      # TODO: Support product_id in BaseStore and the enriched-event schema, enrichment, queries, and dedup keys.
      # Adding a product_id key here alone would be ignored. StoreFactory also needs a product-compatible path.
      filters = if selected_metered_item.billing_segment
        {}
      else
        {charge_id: selected_metered_item.charge.id}
      end

      grouped_by_keys = grouped_by_keys(selected_metered_item:)
      filters[:grouped_by] = grouped_by_keys if grouped_by_keys.present?

      presentation_group_keys_values = selected_metered_item.presentation_group_keys_values
      if presentation_group_keys_values.present?
        filters[:presentation_by] = presentation_group_keys_values & (options.usage_filters.filter_by_presentation || presentation_group_keys_values)
      end

      if selected_metered_item.billing_segment || selected_metered_item.charge_filter.present?
        if selected_metered_item.charge_filter
          # Aggregations::BaseService retains this object for charge_filter_id cache lookups;
          # WeightedSumService and CustomService also scope cached state by it. CustomService reads
          # its custom_properties, while BaseStore extracts its ID for enriched-event queries.
          filters[:charge_filter] = selected_metered_item.charge_filter
        end

        # NOTE: Matching and ignored filters are only used to filter events when querying the store.
        #       When the aggregation is bypassed, no event is queried, so computing them is a waste
        #       (see BillableMetrics::Aggregations::BaseService#should_bypass_aggregation?).
        if !bypass_aggregation || selected_metered_item.billable_metric.recurring?
          matching_and_ignored_filters = selected_metered_item.matching_and_ignored_filters
          filters[:matching_filters] = matching_and_ignored_filters.matching_filters
          filters[:ignored_filters] = matching_and_ignored_filters.ignored_filters
        end
      end

      if options.usage_filters.filter_by_group.present?
        # when pricing group keys on a charge are "workspace" and "user", and filter_by_group is {"workspace" => ["A"]},
        # we want to remove the grouping keys "workspace", but keep the grouping key "user", so the usage will still be granular within the workspace
        options.usage_filters.filter_by_group.keys.each { |key| filters[:grouped_by]&.delete(key) }
        # NOTE: filters[:matching_filters] may come from ChargeFilter#to_h_with_all_values
        # which returns a frozen hash, so we must not mutate it in place.
        # expected matching_filters format is { "workspace" => ["A", "B"], "user" => ["U1", "U2"] }
        filters[:matching_filters] = (filters[:matching_filters] || {}).merge(options.usage_filters.filter_by_group)
      end

      filters
    end

    def validate!
      unless billing_context.is_a?(Billing::Context)
        raise ArgumentError, "billing_context must be a Billing::Context"
      end

      unless metered_item.is_a?(MeteredItem)
        raise ArgumentError, "metered_item must be a Fees::ChargeService::MeteredItem"
      end

      unless options.is_a?(Options)
        raise ArgumentError, "options must be a Fees::ChargeService::Options"
      end

      return unless options.apply_taxes

      unless plan
        raise ArgumentError, "plan is required when applying taxes"
      end

      unless customer
        raise ArgumentError, "customer is required when applying taxes"
      end
    end
  end
end
