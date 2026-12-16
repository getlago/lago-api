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
        # a card starting, or a version without a rate yet taking over, during the segment only
        # changes the rank of the events from then on. The other aggregations cannot be split that
        # way, so they rank them as priced at the segment's end: a recurring metric, a weighted sum or
        # a custom aggregation carries state from one event to the next, and a unique count would
        # count a value seen on both sides of the instant twice.
        def filter_precedence(filter, at: nil)
          at = event_wise? ? (at || billing_segment.started_at) : billing_segment.ended_at
          windows = billing_segment.priced_product_filters[filter.id]
          priced = windows&.any? { |from, to| from <= at && (to.nil? || at < to) }

          [priced ? 0 : 1, *super(filter)]
        end

        # The [from, to) parts of the segment where the filter and the selected one each keep their
        # rank, with both ranks, when either changes inside the segment.
        def precedence_windows(filter)
          return unless event_wise?

          changes = [filter, selected_filter].compact.uniq(&:id).flat_map { rank_changes(it) }
          return if changes.empty?

          instants = [billing_segment.started_at, *changes].sort.slice_when { |a, b| a != b }.map(&:first)
          instants.zip(instants.drop(1)).map do |from, to|
            [from, to, filter_precedence(filter, at: from), filter_precedence(selected_filter, at: from)]
          end
        end

        def with_filter(filter)
          self.class.new(billing_segment:, filter:)
        end

        private

        # The instants the filter's rank changes at, none when it keeps one rank over the segment.
        def rank_changes(filter)
          windows = billing_segment.priced_product_filters[filter.id]
          return [] if windows.nil? || windows == [[billing_segment.started_at, nil]]

          windows.flatten.compact
        end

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
