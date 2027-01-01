# frozen_string_literal: true

module Fees
  class ChargeService
    module Sources
      BillingSegment = Data.define(:billing_segment, :product_filter, :max_timestamp, :cycle_coverage_window, :cycle_duration_in_days) do
        def initialize(billing_segment:, product_filter: nil, max_timestamp: nil, cycle_coverage_window: nil, cycle_duration_in_days: nil)
          unless billing_segment.is_a?(::BillingSegment)
            raise ArgumentError, "billing_segment must be a BillingSegment"
          end

          unless billing_segment.contract_rate_card.rate_card.product.metered?
            raise ArgumentError, "billing_segment must belong to a metered product; fixed products cannot be metered"
          end

          @cache = {}
          super
        end

        delegate :organization_id,
          :elapsed_period_ratio,
          :rate,
          :contract,
          :contract_rate_card,
          :rate_card_rate,
          :rate_override,
          :pricing_unit,
          to: :billing_segment

        delegate :charge, :charge_id, to: :product
        delegate :billable_metric, to: :product
        delegate :display_on_invoice?, :regroup_paid_fees_invoice?, to: :rate_card

        def fee_type
          :product
        end

        def invoiceable
          product
        end

        def selected_filter
          product_filter
        end

        def filter_association
          :product_filter
        end

        def pricing_buckets(event: nil)
          unless event
            return [] if rate_card.product_filter && rate_card.product_filter.to_h_with_all_values.empty?

            return [with_filter(rate_card.product_filter)]
          end

          matching_filter = Events::BillingPeriodFilters::EventMatchingService.call(
            target_filter: Events::BillingPeriodFilters::FilterTarget.from_billing_segment(billing_segment:),
            event:
          ).filter

          return [] unless matching_filter == rate_card.product_filter

          [with_filter(matching_filter)]
        end

        def true_up_filter_id
          rate_card.product_filter_id
        end

        def with_default_filter
          with_filter(nil)
        end

        def with_filter(filter)
          with(product_filter: filter)
        end

        def boundaries
          # Fee coverage and billable usage stay segment-local, including when tiers use earlier usage.
          BillingPeriodBoundaries.new(
            from_datetime: billing_segment.started_at,
            to_datetime: billing_segment.ended_at,
            charges_from_datetime: billing_segment.started_at,
            charges_to_datetime: billing_segment.ended_at,
            charges_duration: duration_in_days,
            timestamp: billing_segment.billing_at,
            max_timestamp:
          )
        end

        def aggregation_boundaries
          window = boundaries.aggregation_boundaries.merge(from_datetime: billing_segment.usage_started_at)
          if cycle_duration_in_days && billable_metric.weighted_sum_agg? && billable_metric.recurring? && rate_card.arrears?
            return window.merge(charges_duration: cycle_duration_in_days)
          end
          return window unless cycle_weighted_sum?

          cutoff = [max_timestamp, billing_segment.ended_at].min if max_timestamp
          # Recurring usage projects the current level to the segment end, but never reads future events.
          ends_at = billable_metric.recurring? ? billing_segment.ended_at : cutoff || billing_segment.ended_at
          window.merge(charges_duration: cycle_coverage_days, to_datetime: ends_at, max_timestamp: cutoff)
        end

        def properties
          billing_segment.rate_properties
        end

        def currency
          Money::Currency.new(billing_segment.currency)
        end

        def pricing_structure
          ChargeModels::PricingStructure.from_billing_segment(billing_segment)
        end

        # NOTE: Product-catalog pricing groups will move to product/plan data once that feature is supported.
        def pricing_group_keys
          properties["pricing_group_keys"]&.uniq || []
        end

        # NOTE: Product-catalog presentation groups will move to product/plan data once that feature is supported.
        def presentation_group_keys_values
          []
        end

        def matching_and_ignored_filters
          @cache[:matching_and_ignored_filters] ||= Events::BillingPeriodFilters::MatchingAndIgnoredService.call(
            target_filter: Events::BillingPeriodFilters::FilterTarget.from_billing_segment(
              billing_segment:,
              filter: product_filter || billing_segment.empty_product_filter
            )
          )
        end

        def pay_in_advance?
          rate_card.advance?
        end

        def prorated?
          rate_card.proration?
        end

        def invoiceable?
          display_on_invoice?
        end

        def applied_pricing_unit
          return nil unless pricing_unit

          Fees::AmountsService::AppliedPricingUnit.from_pricing_unit(
            pricing_unit:,
            conversion_rate: billing_segment.pricing_unit_conversion_rate
          )
        end

        private

        def product
          rate_card.product
        end

        def rate_card
          billing_segment.contract_rate_card.rate_card
        end

        def cycle_weighted_sum?
          return false unless cycle_coverage_window

          billable_metric.weighted_sum_agg? && rate_card.arrears? && contract_rate_card.billing_scope_cycle?
        end

        def cycle_coverage_days
          Billing::Days.between(cycle_coverage_window.begin, cycle_coverage_window.end, timezone: billing_segment.billing_timezone)
        end

        def duration_in_days
          segment_duration = billing_segment.duration_in_days
          return segment_duration unless rate_card.proration? && billable_metric.recurring?

          proration_ratio = billing_segment.proration_ratio.to_f
          return segment_duration unless proration_ratio.positive?

          (segment_duration / proration_ratio).round
        end
      end
    end
  end
end
