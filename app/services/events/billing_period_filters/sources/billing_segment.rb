# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    module Sources
      BillingSegment = Data.define(:billing_segment, :filter) do
        include FilterSource

        delegate :billable_metric, to: :product
        delegate :target_key, to: :billing_segment

        # A filter the contract prices wins over one it does not, which has no bucket to bill on.
        # Usage matching only unpriced filters still stays out of the default bucket.
        #
        # An event ranks the filters as priced at its own instant, the segment's start by default, so
        # a card starting during the segment takes over only the events from then on. An aggregation
        # carrying state from one event to the next (a recurring metric, a weighted sum, unique counts
        # with removals) cannot be split that way, so it ranks them as priced by the segment's end.
        def filter_precedence(filter, at: nil)
          at = event_wise? ? (at || billing_segment.started_at) : billing_segment.ended_at
          from = billing_segment.priced_product_filters[filter.id]

          [(from && from <= at) ? 0 : 1, *super(filter)]
        end

        # The instant a card starts to price the filter, when it falls inside the segment: before it,
        # the filter ranks as unpriced.
        def priced_from_within(filter)
          return unless event_wise?

          from = billing_segment.priced_product_filters[filter.id]
          from if from && from > billing_segment.started_at
        end

        def with_filter(filter)
          self.class.new(billing_segment:, filter:)
        end

        private

        # Aggregations pricing each event on its own, so their events can be split at an instant.
        def event_wise?
          metric = billable_metric
          !metric.recurring? && (metric.count_agg? || metric.sum_agg? || metric.max_agg? || metric.latest_agg?)
        end

        def filter_owner
          product
        end

        def product
          billing_segment.contract_rate_card.product
        end
      end
    end
  end
end
