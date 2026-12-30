# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    module Sources
      BillingSegment = Data.define(:billing_segment, :filter) do
        include FilterSource

        delegate :billable_metric, to: :product
        delegate :target_key, to: :billing_segment

        # A filter the contract prices wins over one it does not, which has no bucket to bill on.
        # Usage matching only unpriced filters still stays out of the default bucket. In between, a card
        # added to the active contract with a past start ranks after the filters priced by then, which
        # may have billed the usage, and before the unpriced ones (BillingSegment#backdated_product_filters).
        #
        # An event ranks the filters as priced at its own instant, the segment's start by default, so
        # a card starting, or a version without a rate yet taking over, during the segment only
        # changes the rank of the events from then on. The other aggregations cannot be split that
        # way, so they rank them as priced at the segment's end: a recurring metric, a weighted sum or
        # a custom aggregation carries state from one event to the next, and a unique count would
        # count a value seen on both sides of the instant twice.
        def filter_precedence(filter, at: nil)
          at = event_wise? ? (at || billing_segment.started_at) : billing_segment.ended_at

          [*pricing_rank(filter, at), *super(filter)]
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

        def pricing_rank(filter, at)
          return [0, 0, 0] if window_at(billing_segment.priced_product_filters[filter.id], at)

          backdated = window_at(billing_segment.backdated_product_filters[filter.id], at)
          backdated ? [1, *backdated.last] : [2, 0, 0]
        end

        def window_at(windows, at)
          windows&.find { |from, to| from <= at && (to.nil? || at < to) }
        end

        # The instants the filter's rank changes at after the segment's start, none when it keeps one rank.
        # Runs for each pair of filters compared, so it builds no intermediate arrays.
        def rank_changes(filter)
          changes = []
          [billing_segment.priced_product_filters, billing_segment.backdated_product_filters].each do |filters|
            filters[filter.id]&.each do |from, to|
              changes << from if from > billing_segment.started_at
              changes << to if to
            end
          end
          changes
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
