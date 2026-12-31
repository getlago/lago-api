# frozen_string_literal: true

module Invoices
  class CustomerUsageService < BaseService
    Result = BaseResult[:invoice, :usage, :fees_taxes]

    PREFILTER_CACHE_TTL = 15.seconds

    def initialize(
      customer:,
      subscription:,
      timestamp: Time.current,
      apply_taxes: true,
      with_cache: true,
      max_timestamp: nil,
      with_projection: false,
      with_zero_units_filters: true,
      usage_filters: UsageFilters::NONE,
      use_usage_buckets: false,
      cache_prefilter: false,
      reuse_tax_rates: false,
      rescue_tax_provider_errors: false,
      plan_charge_cache: nil
    )
      super

      @apply_taxes = apply_taxes
      @customer = customer
      @subscription = subscription
      @timestamp = timestamp # To not set this value if without disabling the cache
      @with_cache = with_cache
      @with_projection = with_projection
      @with_zero_units_filters = with_zero_units_filters
      @usage_filters = usage_filters
      @use_usage_buckets = use_usage_buckets
      @cache_prefilter = cache_prefilter
      @reuse_tax_rates = reuse_tax_rates
      @rescue_tax_provider_errors = rescue_tax_provider_errors
      @plan_charge_cache = plan_charge_cache

      # NOTE: used to force charges_to_datetime boundary
      @max_timestamp = max_timestamp
    end

    def self.with_external_ids(customer_external_id:, external_subscription_id:, organization_id:, apply_taxes: true,
      with_projection: false, usage_filters: UsageFilters::NONE, use_usage_buckets: false, cache_prefilter: false,
      rescue_tax_provider_errors: false)
      customer = Customer.find_by!(external_id: customer_external_id, organization_id:)
      subscription = customer&.active_subscriptions&.find_by(external_id: external_subscription_id)
      new(customer:, subscription:, apply_taxes:, with_projection:, usage_filters:, use_usage_buckets:, cache_prefilter:,
        rescue_tax_provider_errors:)
    rescue ActiveRecord::RecordNotFound
      result.not_found_failure!(resource: "customer")
    end

    def self.with_ids(organization_id:, customer_id:, subscription_id:, apply_taxes: true, with_projection: false, use_usage_buckets: false)
      customer = Customer.find_by(id: customer_id, organization_id:)
      subscription = customer&.active_subscriptions&.find_by(id: subscription_id)
      new(customer:, subscription:, apply_taxes:, with_projection:, use_usage_buckets:)
    rescue ActiveRecord::RecordNotFound
      result.not_found_failure!(resource: "customer")
    end

    def call
      return result.not_found_failure!(resource: "customer") unless customer
      return result.not_allowed_failure!(code: "no_active_subscription") if subscription.blank?
      return result.not_allowed_failure!(code: "full_usage_not_allowed") if usage_filters.full_usage && !querying_full_usage_allowed
      return result.not_found_failure!(resource: "charge") if charges.empty? && usage_filters.has_charge_filter?

      usage = compute_usage
      return result if result.failure?

      result.usage = usage
      result.invoice = invoice
      result
    rescue BaseService::ThrottlingError => error
      result.too_many_provider_requests_failure!(provider_name: error.provider_name, error:)
    end

    private

    attr_reader :customer, :invoice, :subscription, :timestamp, :apply_taxes, :with_cache, :max_timestamp, :with_projection, :with_zero_units_filters
    attr_reader :usage_filters, :use_usage_buckets, :cache_prefilter, :reuse_tax_rates, :rescue_tax_provider_errors, :plan_charge_cache

    delegate :plan, to: :subscription
    delegate :billing_entity, to: :customer

    def charges
      return @charges if defined?(@charges)

      @charges = if plan_charge_cache && usage_filters.equal?(UsageFilters::WITHOUT_PRESENTATION_FILTER)
        # Share only the loaded pricing configuration, not the metered items or their subscription windows.
        plan_charge_cache[[subscription.organization_id, subscription.plan_id]] ||= charge_scope.load
      else
        charge_scope
      end
    end

    def charge_scope
      scope = plan.charges
        .joins(:billable_metric)
        .includes(:taxes, :applied_pricing_unit, billable_metric: :organization, filters: {values: :billable_metric_filter})
      if usage_filters.filter_by_charge_id.present?
        scope.where(id: usage_filters.filter_by_charge_id)
      elsif usage_filters.filter_by_charge_code.present?
        scope.where(code: usage_filters.filter_by_charge_code)
      elsif usage_filters.filter_by_metric_code.present?
        scope.where(billable_metrics: {code: usage_filters.filter_by_metric_code})
      else
        scope
      end
    end

    # NOTE: Since computing customer usage could take some time as it as to
    #       loop over a lot of records in database, the result is stored in a cache store.
    #       - Each charge result is stored in its own fragmented cache
    #       - The cache expiration is set to the end of the billing period
    #       - Cache will be automatically cleared if a new event is sent for a specific charge
    def compute_usage
      @invoice = Invoice.new(
        organization:,
        billing_entity:,
        customer:,
        issuing_date: boundaries.issuing_date,
        currency: plan.amount_currency
      )

      invoice.fees = compute_charge_fees

      if apply_taxes && customer_provider_taxation?
        compute_amounts_with_provider_taxes
        # Skip the projection queries of format_usage: the request answers the provider failure.
        return if result.failure?
      elsif apply_taxes
        compute_amounts
      else
        compute_amounts_without_tax
      end

      format_usage
    end

    def organization
      @organization ||= subscription.organization
    end

    def compute_charge_fees
      fees = []
      filters = event_filters(subscription, boundaries).filter_targets

      metered_items.each do |metered_item|
        fees += charge_usage(metered_item, filters[metered_item.charge.target_key] || {})
      end

      return fees if usage_filters.has_charge_filter?

      fees.sort_by { |f| f.billable_metric.name.downcase }
    end

    def metered_items
      @metered_items ||= charges.map do |charge|
        Fees::ChargeService::MeteredItem.from_charge(charge:, boundaries: applied_boundaries)
      end
    end

    def applied_boundaries
      return @applied_boundaries if defined?(@applied_boundaries)

      @applied_boundaries = if max_timestamp
        boundaries.dup.tap { it.max_timestamp = max_timestamp }
      else
        boundaries
      end
    end

    def charge_usage(metered_item, applied_filters)
      charge = metered_item.charge

      cache_middleware = Subscriptions::ChargeCacheMiddleware.new(
        subscription:,
        charge:,
        to_datetime: boundaries.charges_to_datetime,
        cache: charge_cache_enabled?,
        full_usage: usage_filters.full_usage,
        last_seen_at: applied_filters
      )

      Fees::ChargeService
        .call!(
          invoice:,
          metered_item:,
          billing_context: Billing::Context.from(subscription:),
          cache_middleware:,
          filtered_aggregations: applied_filters.keys,
          provider:,
          options: Fees::ChargeService::Options.new(
            context: :current_usage,
            with_zero_units_filters:,
            usage_filters:,
            # NOTE: current usage is computed on a non-persisted invoice, so adjusted fees never apply
            skip_adjusted_fees: true
          )
        )
        .fees
    end

    def provider
      @provider ||= Events::Stores::Provider.new(
        organization:,
        billing_context: Billing::Context.from(subscription:),
        boundaries:,
        serve_current_usage_from_buckets: use_usage_buckets,
        usage_filters:,
        charges:,
        # Its stored totals are a cache like the fees one: a caller asking for none, such as the
        # usage buckets comparison or the daily usage backfill run at a frozen time, reads every event.
        incremental_charge_cache: with_cache && organization.feature_flag_enabled?(:incremental_charge_cache)
      )
    end

    def boundaries
      return @boundaries if @boundaries.present?

      from = usage_filters.full_usage ? subscription.started_at : date_service.from_datetime
      charges_from = usage_filters.full_usage ? subscription.started_at : date_service.charges_from_datetime

      @boundaries = BillingPeriodBoundaries.new(
        from_datetime: from,
        to_datetime: date_service.to_datetime,
        charges_from_datetime: charges_from,
        charges_to_datetime: date_service.charges_to_datetime,
        issuing_date: date_service.next_end_of_period,
        charges_duration: date_service.charges_duration_in_days,
        timestamp:
      )
    end

    def date_service
      @date_service ||= Subscriptions::DatesService.new_instance(subscription, timestamp, current_usage: true)
    end

    def compute_amounts
      invoice.fees_amount_cents = invoice.fees.sum(&:amount_cents)
      plan = subscription.plan
      charge_taxes_cache = {}

      invoice.fees.each do |fee|
        taxes_result = Fees::ApplyTaxesService.call(fee:, customer:, plan:, charge_taxes_cache:)
        taxes_result.raise_if_error!
      end

      taxes_result = Invoices::ApplyTaxesService.call(invoice:)
      taxes_result.raise_if_error!

      invoice.total_amount_cents = invoice.fees_amount_cents + invoice.taxes_amount_cents
    end

    def compute_amounts_without_tax
      invoice.fees_amount_cents = invoice.fees.sum(&:amount_cents)
      invoice.taxes_amount_cents = 0
      invoice.taxes_rate = 0
      invoice.total_amount_cents = invoice.fees_amount_cents
    end

    def compute_amounts_with_provider_taxes
      # NOTE: Only fees with a positive amount can incur tax, so non-taxable fees are
      #       excluded from the provider request. This also keeps the payload under the
      #       provider line-item limit (Anrok/Avalara reject payloads above 1200 items).
      #       Excluded fees owe no tax and keep their default zero taxes in the usage response.
      taxable_fees = invoice.fees.select(&:taxable?)

      # NOTE: With no taxable fees the provider request would carry an empty line-item
      #       array, which Anrok/Avalara reject. There is no tax to compute, so fall back
      #       to the zero-tax path and skip the provider entirely.
      return compute_amounts_without_tax if taxable_fees.empty?

      invoice.fees_amount_cents = invoice.fees.sum(&:amount_cents)

      # NOTE: Set the sub total so Invoices::ApplyProviderTaxesService prorates taxes_rate
      #       by amount (like persisted invoices) instead of falling back to its zero-amount
      #       count-based branch, which would dilute the rate with the excluded non-taxable fees.
      invoice.sub_total_excluding_taxes_amount_cents = invoice.fees_amount_cents

      taxes_result = begin
        TaxProviders.for_customer(customer).draft(invoice:, fees: taxable_fees, reuse_tax_rates:)
      # The jobs retry on these transient errors, which a request cannot wait for: only a caller
      # answering a request (rescue_tax_provider_errors) turns them into a failure.
      rescue *Integrations::Aggregator::Taxes::ProviderFailures.errors => error
        raise unless rescue_tax_provider_errors

        return Integrations::Aggregator::Taxes::ProviderFailures.fail!(result:, error:, provider: tax_provider)
      end

      return result.validation_failure!(errors: {tax_error: [taxes_result.error.message]}) unless taxes_result.success?

      result.fees_taxes = taxes_result.fees
      fee_taxes_by_key = Integrations::Aggregator::Taxes::TaxResult.index_first_by(result.fees_taxes, key: :item_key)

      taxable_fees.each do |fee|
        res = Fees::ApplyProviderTaxesService.call(fee:, fee_taxes: fee_taxes_by_key[fee.item_key])
        res.raise_if_error!
      end

      res = Invoices::ApplyProviderTaxesService.call(invoice:, provider_taxes: result.fees_taxes)
      res.raise_if_error!

      invoice.total_amount_cents = invoice.fees_amount_cents + invoice.taxes_amount_cents
    end

    def format_usage
      SubscriptionUsage.new(
        from_datetime: boundaries.charges_from_datetime.iso8601,
        to_datetime: boundaries.charges_to_datetime.iso8601,
        issuing_date: invoice.issuing_date.iso8601,
        currency: invoice.currency,
        amount_cents: invoice.fees_amount_cents,
        total_amount_cents: invoice.total_amount_cents,
        taxes_amount_cents: invoice.taxes_amount_cents,
        fees: invoice.fees,
        projections:
      )
    end

    def projections
      return unless with_projection

      timezone = customer.applicable_timezone
      projections_by_fee = invoice.fees.each_with_object({}.compare_by_identity) do |fee, by_fee|
        by_fee[fee] = Fees::ProjectionService.call!(fee:, metered_item: metered_item_for(fee), timezone:).projection
      end

      UsageProjections.new(projections_by_fee)
    end

    # Default-filter fees carry no charge filter and are priced with the charge properties.
    def metered_item_for(fee)
      @metered_items_by_charge_id ||= metered_items.index_by(&:charge_id)
      metered_item = @metered_items_by_charge_id.fetch(fee.charge_id)

      if fee.charge_filter
        metered_item.with_filter(fee.charge_filter)
      else
        metered_item
      end
    end

    def customer_provider_taxation?
      @customer_provider_taxation ||= invoice.customer.tax_customer
    end

    def tax_provider
      customer.tax_customer.integration.provider_key
    end

    # Only the charges being computed are billed, so restricting the event lookup to their codes
    # avoids resolving combinations for the rest of the plan. The ingestion timestamps are requested
    # only when the charge cache can actually read them.
    def event_filters(subscription, boundaries)
      Events::BillingPeriodFilterService.for_charges!(
        subscription:,
        boundaries:,
        codes: filtered_metric_codes,
        with_last_seen_at: charge_cache_enabled?,
        precomputed_filters:,
        combinations_cache_ttl: (PREFILTER_CACHE_TTL if prefilter_cache_enabled?),
        incremental_combinations: organization.feature_flag_enabled?(:usage_prefilter_incremental),
        preloaded_charges: charges.to_a
      )
    end

    # Opt-in per caller and per organization: the pre-filter result is reused for a few seconds, so
    # events ingested meanwhile are missed until it expires. Callers reacting to new events (alerts,
    # wallets) must not pass cache_prefilter.
    def prefilter_cache_enabled?
      cache_prefilter && with_cache && organization.feature_flag_enabled?(:usage_prefilter_short_cache)
    end

    def precomputed_filters
      @precomputed_filters ||= metered_items.each_with_object({}) do |metered_item, filters|
        next unless provider.serves_whole_charge_from_buckets?(
          metered_item:,
          boundaries: metered_item.aggregation_boundaries
        )

        filters[metered_item.charge] = provider.precomputed_filter_ids(charge_id: metered_item.charge_id)
      end
    end

    # nil when every charge of the plan is computed, so the whole plan is looked up as before.
    def filtered_metric_codes
      return nil unless usage_filters.has_charge_filter?

      charges.except(:includes).joins(:billable_metric).distinct.pluck("billable_metrics.code")
    end

    # Single gate for the charge cache: it drives both the middleware passed to Fees::ChargeService
    # and whether the ingestion timestamps are requested. The two must never diverge, because a nil
    # timestamp written into a live cache stays valid forever (see Events::BillingPeriodFilterService).
    # Usage filtered by group is never cached, as its fees are a subset of the charge fees.
    def charge_cache_enabled?
      with_cache &&
        usage_filters.filter_by_group.blank? &&
        (!usage_filters.full_usage || full_usage_cache_enabled?)
    end

    # skip_grouping and filter_by_presentation change the fees but are absent from the cache key, so
    # a full usage entry is only written when neither of them narrows the request.
    def full_usage_cache_enabled?
      organization.granular_lifetime_usage_enabled? &&
        !usage_filters.skip_grouping &&
        usage_filters.filter_by_presentation.nil?
    end

    def querying_full_usage_allowed
      return false unless organization.granular_lifetime_usage_enabled?

      any_filter_present = usage_filters.has_charge_filter? || usage_filters.filter_by_group.present?
      subscription_has_prorated_charges = charges.where(prorated: true).exists?

      # full usage is only allowed for subscriptions without prorated charges
      # and only when filtering by charge or by group
      !subscription_has_prorated_charges && any_filter_present
    end
  end
end
