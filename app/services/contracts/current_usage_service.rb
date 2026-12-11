# frozen_string_literal: true

module Contracts
  # Prices, for each card effective at the timestamp, the billing window open at that instant,
  # through the code that invoices it.
  class CurrentUsageService < BaseService
    Filters = BaseFilters[:rate_card_code, :product_code, :product_filter_code, :product_type,
      :product_ids, :product_category_ids, :without_product_category, :product_filter_ids, :without_product_filter]

    Result = BaseResult[:contract, :rate_card_usages, :amount_cents, :taxes_amount_cents, :total_amount_cents, :taxes_unavailable,
      :usage_path, :bucket_served_segment_keys]

    # The item a metered segment is priced with: its usage stops at the timestamp, or at the
    # segment's end when it closed before.
    def self.metered_item(billing_segment, timestamp:, product_filter: nil, obligation: nil)
      Fees::ChargeService::MeteredItem.from_billing_segment(
        billing_segment:, product_filter:, max_timestamp: [timestamp, billing_segment.ended_at].min,
        cycle_coverage_window: obligation&.cycle_coverage_window, cycle_duration_in_days: obligation&.cycle_duration_in_days
      )
    end

    def self.metered_and_started?(billing_segment, timestamp:)
      billing_segment.contract_rate_card.rate_card.product.metered? && billing_segment.started_at <= timestamp
    end

    # `use_usage_buckets` serves the metered segments from the product usage buckets when the
    # organization has them, as Invoices::CustomerUsageService does for a subscription.
    # `latency_caller` times the usage computation under that caller's name, taxes excluded: a tax
    # provider round trip would hide the difference between the events and the buckets.
    # `report_bucket_served_segments` lists the segments it served, which only the parity comparison
    # and the realtime alerts read: finding them may cost a bucket read no fee needed.
    # `contract_rate_card_ids` is an internal pricing target, not a filter on candidate versions.
    # `rescue_tax_provider_errors` answers the tax provider's transient errors as a failure, for a
    # request; a caller that retries them (a job) passes false, as with Invoices::CustomerUsageService.
    def initialize(contract:, timestamp: Time.current, apply_taxes: true, untaxed_on_provider_failure: false, filters: {}, search_term: nil,
      use_usage_buckets: false, latency_caller: nil, report_bucket_served_segments: false, contract_rate_card_ids: nil,
      reuse_tax_rates: false, arrears_only: false, rescue_tax_provider_errors: true)
      @contract = contract
      @timestamp = timestamp
      @apply_taxes = apply_taxes
      @untaxed_on_provider_failure = untaxed_on_provider_failure
      @filters = Filters.new(**(filters || {}))
      @search_term = search_term
      @use_usage_buckets = use_usage_buckets
      @latency_caller = latency_caller
      @report_bucket_served_segments = report_bucket_served_segments
      @contract_rate_card_ids = contract_rate_card_ids
      @reuse_tax_rates = reuse_tax_rates
      @arrears_only = arrears_only
      @rescue_tax_provider_errors = rescue_tax_provider_errors
      super
    end

    def call
      if filters[:product_type].present? && !Product::PRODUCT_TYPES.value?(filters[:product_type])
        return result.single_validation_failure!(
          field: :product_type,
          error_code: "value_is_invalid",
          meta: {allowed_values: Product::PRODUCT_TYPES.values}
        )
      end

      result.contract = contract

      # Only a contract that took effect has usage: a draft, a pending or a canceled one never billed,
      # even once its planned start date has passed.
      result.bucket_served_segment_keys = Set.new
      started_at = Time.current
      result.rate_card_usages, result.usage_path = if (contract.active? || contract.terminated?) && !past_contract_end?
        rate_card_usages
      else
        [[], "none"]
      end
      if latency_caller
        Yabeda.realtime_usage.contract_usage_duration.measure({caller: latency_caller, path: result.usage_path}, Time.current - started_at)
      end

      result.taxes_unavailable = false
      apply_taxes_to(result.rate_card_usages.flat_map(&:fees)) if apply_taxes
      return result if result.failure?

      result.amount_cents = result.rate_card_usages.sum(&:amount_cents)
      result.taxes_amount_cents = result.rate_card_usages.sum(&:taxes_amount_cents)
      result.total_amount_cents = result.amount_cents + result.taxes_amount_cents
      result
    end

    private

    attr_reader :contract, :timestamp, :apply_taxes, :untaxed_on_provider_failure, :filters, :search_term, :use_usage_buckets,
      :latency_caller, :report_bucket_served_segments, :contract_rate_card_ids, :reuse_tax_rates, :arrears_only,
      :rescue_tax_provider_errors, :units_histories

    delegate :customer, to: :contract

    def past_contract_end?
      ends_at = contract.billing_ends_at
      ends_at.present? && timestamp > ends_at
    end

    def preload_schedule_inputs(cards)
      return if cards.empty?

      ActiveRecord::Associations::Preloader.new(records: cards, associations: [{rate_card: :rates}, {rate_phases: :rate_override}]).call
      metered_cards = cards.select do |card|
        rate_card = card.rate_card
        rate_card.rates.any? && rate_card.product.metered?
      end
      if metered_cards.any?
        ActiveRecord::Associations::Preloader.new(records: metered_cards, associations: {rate_card: {product: :billable_metric}}).call
      end
    end

    def preload_pricing_inputs(obligations)
      cards = obligations.keys
      if cards.any?
        ActiveRecord::Associations::Preloader.new(records: cards, associations: [:organization, {product: [:billable_metric, :product_category]}]).call
        metered_cards, fixed_cards = cards.partition { |card| card.product.metered? }
        if metered_cards.any?
          ActiveRecord::Associations::Preloader.new(records: metered_cards, associations: {product: {filters: {values: :billable_metric_filter}}}).call
        end
        @advance_operations = advance_operations(fixed_cards, obligations)
        @units_histories = ContractRateCardUnitsHistoryQuery.call!(organization: contract.organization, contract_rate_cards: fixed_cards).histories
      end
      codes = cards.filter_map { |card| card.rate_card.applied_pricing_unit_code.presence }.uniq
      @pricing_units_by_code = codes.any? ? contract.organization.pricing_units.where(code: codes).index_by(&:code) : {}
    end

    def advance_operations(fixed_cards, obligations)
      cards = fixed_cards.select { it.rate_card.advance? }
      return {} if cards.empty?

      arrivals = BillingOperation.where(action_type: "renew_fixed_advance").or(BillingOperation.units_changes)
      arrivals.where(organization: contract.organization, customer:, contract_rate_card: cards,
        target_cycle_started_at: obligations.map { |_, obligation| obligation.cycle.started_at },
        billing_at: ..timestamp, cancelled_at: nil)
        .includes(segments: [:rate_card_rate, :rate_override]).order(:billing_at, :created_at, :id)
        .group_by { |operation| [operation.contract_rate_card_id, operation.target_cycle_started_at] }
    end

    # Filtered after the version selection, so that a superseded version never stands in for
    # the card that replaced it.
    def selected_cards
      cards = effective_cards
      cards = cards.reject { |card| card.rate_card.advance? } if arrears_only
      cards.select do |card|
        (contract_rate_card_ids.nil? || contract_rate_card_ids.include?(card.id)) && matches_filters?(card) && matches_search?(card)
      end
    end

    def effective_cards
      cards = contract.applied_rate_cards
        .starting_before_contract_end
        .includes(rate_card: [{product_filter: {values: :billable_metric_filter}}, :product])
        .order(:effective_date, :created_at, :id)
        .to_a
      ContractRateCards::SelectEffectiveService.call!(contract_rate_cards: cards, at: timestamp).contract_rate_cards
    end

    def matches_filters?(card)
      rate_card = card.rate_card
      product = rate_card.product
      return false if filters[:product_ids].present? && filters[:product_ids].exclude?(product.id)
      return false unless matches_optional_id?(product.product_category_id,
        ids: filters[:product_category_ids], include_missing: filters[:without_product_category])
      return false unless matches_optional_id?(rate_card.product_filter_id,
        ids: filters[:product_filter_ids], include_missing: filters[:without_product_filter])

      values = {
        rate_card_code: rate_card.code,
        product_code: product.code,
        product_filter_code: rate_card.product_filter&.code,
        product_type: product.product_type
      }

      values.all? { |name, value| filters[name].blank? || filters[name] == value }
    end

    # Within each dimension, a listed ID or the missing-ID flag can admit a card.
    def matches_optional_id?(id, ids:, include_missing:)
      if ids.blank? && include_missing.blank?
        true
      else
        (include_missing.present? && id.nil?) || Array(ids).include?(id)
      end
    end

    def matches_search?(card)
      return true if search_term.blank?

      rate_card = card.rate_card
      haystacks = [rate_card.name, rate_card.code, rate_card.product.name, (rate_card.product_filter || rate_card.product).invoice_name]

      haystacks.any? { |value| value&.downcase&.include?(search_term.downcase) }
    end

    def obligation_for(card)
      if card.rate_card.rates.any?
        Billing::RateCards::BuildScheduleService.call!(contract_rate_card: card).schedule.obligation_at(timestamp)
      end
    end

    def billing_segments(card, obligation)
      quantities = if card.product.fixed?
        BillingOperations::ResolveFixedUnitsService.call!(contract_rate_card: card, obligation:, history: units_histories.fetch(card.id)).inputs
      else
        {}
      end
      obligation.segments.map do |segment|
        BillingSegments::BuildService.call!(
          contract_rate_card: card, **obligation.pricing_inputs_for(segment).merge(quantities.fetch(segment, {})), pricing_units_by_code: @pricing_units_by_code
        ).billing_segment
      end
    end

    def rate_card_usages
      cards = selected_cards
      preload_schedule_inputs(cards)
      obligations = cards.index_with { |card| obligation_for(card) }.compact
      preload_pricing_inputs(obligations)

      segmented = obligations.map { |card, obligation| [card, obligation, billing_segments(card, obligation)] }
      provider = usage_provider(segmented.flat_map(&:last))
      usages = segmented
        .map { |card, obligation, segments| rate_card_usage(card, obligation, segments, provider) }
        .sort_by { |usage| usage_order(usage) }

      result.bucket_served_segment_keys = bucket_served_segment_keys(provider) if provider && report_bucket_served_segments
      [usages, usage_path(segmented.flat_map(&:last), provider)]
    end

    # How the metered segments were read: `none` without any, `mixed` when only some came from the
    # buckets. A segment counts as served once a store was built on its buckets.
    def usage_path(billing_segments, provider)
      metered_count = billing_segments.count { |segment| self.class.metered_and_started?(segment, timestamp:) }
      return "none" if metered_count.zero?

      served_count = provider&.served_product_segment_keys&.size.to_i
      if served_count.zero?
        "events"
      elsif served_count == metered_count
        "buckets"
      else
        "mixed"
      end
    end

    def rate_card_usage(card, obligation, billing_segments, provider)
      if card.product.fixed? && card.rate_card.advance?
        return advance_usage(card, obligation, billing_segments)
      end

      cycle_usage_tracker = BillingSegments::BuildCycleUsageTrackerService.call!(segments: billing_segments, obligation:, timestamp:).cycle_usage_tracker
      segments = billing_segments.map do |billing_segment|
        RateCardUsageSegment.new(billing_segment:, fees: compute_fees(billing_segment, cycle_usage_tracker, obligation, provider))
      end

      RateCardUsage.new(
        contract_rate_card: card,
        obligation:,
        rate_phase: card.rate_phases.find { |phase| phase.code == obligation.cycle.phase.code },
        segments:,
        timestamp:
      )
    end

    # Seat counts describe the active configuration. Amounts include the base
    # purchase and only the extra coverage bought in this window.
    def advance_usage(card, obligation, billing_segments)
      history = units_histories.fetch(card.id)
      operations = @advance_operations.fetch([card.id, obligation.cycle.started_at], [])
      base_rows = operations.reject(&:units_change?).flat_map(&:segments)
      adjustments = operations.select(&:units_change?).flat_map do |operation|
        operation.contract_rate_card = card
        BillingOperations::ResolveSegmentsService.call!(operation:, pricing_units_by_code: @pricing_units_by_code).billing_segments
      end
      segments = billing_segments.map do |segment|
        base = base_rows.find { |row| (row.started_at...row.ended_at).cover?(segment.started_at) }
        segment.units = base.units if base
        fees = [BillingOperations::Fees::ComputeService.call!(billing_segment: segment).fee]
        adjustments.each do |adjustment|
          next unless adjustment.started_at.between?(segment.started_at, segment.ended_at)

          fees << BillingOperations::Fees::ComputeService.call!(billing_segment: adjustment).fee
        end
        at = timestamp.clamp(segment.started_at, segment.ended_at)
        segment.units = history.units_at(at) || 0.to_d
        RateCardUsageSegment.new(billing_segment: segment, fees:)
      end
      RateCardUsage.new(contract_rate_card: card, obligation:, timestamp:,
        rate_phase: card.rate_phases.find { it.code == obligation.cycle.phase.code }, segments:)
    end

    # One provider for every segment, so that the metered ones share a single read of the buckets.
    # Without the buckets, each charge computation builds its own, as before.
    def usage_provider(billing_segments)
      return unless use_usage_buckets

      Events::Stores::Provider.new(
        organization: contract.organization,
        billing_context: Billing::Context.from(contract:),
        serve_current_usage_from_buckets: true,
        billing_segments: billing_segments.select { |segment| self.class.metered_and_started?(segment, timestamp:) }
      )
    end

    # The segments this run priced from the buckets, from the provider that priced them: its read is
    # memoized, so the answer cannot drift from what the fees were computed with.
    def bucket_served_segment_keys(provider)
      provider.billing_segments.filter_map do |segment|
        item = self.class.metered_item(segment, timestamp:, product_filter: segment.contract_rate_card.rate_card.product_filter)
        next unless provider.serves_billing_segment_from_buckets?(metered_item: item, boundaries: item.aggregation_boundaries)

        RealtimeUsage::FetchProductBucketsService.segment_key(segment)
      end.to_set
    end

    # Oldest window first; on the same start, the one closing first.
    def usage_order(usage)
      [usage.started_at, usage.ended_at, usage.contract_rate_card.rate_card.code]
    end

    def compute_fees(billing_segment, cycle_usage_tracker, obligation, provider)
      if billing_segment.contract_rate_card.rate_card.product.metered?
        return [] if billing_segment.started_at > timestamp

        Fees::ChargeService.call!(
          invoice: nil,
          cycle_usage_tracker:,
          metered_item: self.class.metered_item(billing_segment, timestamp:, obligation:),
          billing_context: Billing::Context.for_contract_rate_card(billing_segment.contract_rate_card),
          provider:,
          options: Fees::ChargeService::Options.new(context: :current_usage)
        ).fees
      else
        [BillingOperations::Fees::ComputeService.call!(billing_segment:).fee]
      end
    end

    def apply_taxes_to(fees)
      taxes_result = Contracts::ApplyUsageTaxesService.call(
        contract:, fees:, issuing_date: timestamp.in_time_zone(customer.applicable_timezone).to_date, reuse_tax_rates:
      )

      tax_provider_failure { result.fail_with_error!(taxes_result.error) } if taxes_result.failure?
    rescue *Integrations::Aggregator::Taxes::ProviderFailures.errors => error
      if rescue_tax_provider_errors
        tax_provider_failure { Integrations::Aggregator::Taxes::ProviderFailures.fail!(result:, error:, provider: tax_provider) }
      else
        raise
      end
    end

    # The provider fails before any fee is taxed, so the fees are left untaxed as they are.
    def tax_provider_failure
      if untaxed_on_provider_failure
        result.taxes_unavailable = true
      else
        yield
      end
    end

    def tax_provider
      customer.tax_customer.integration.provider_key
    end
  end
end
