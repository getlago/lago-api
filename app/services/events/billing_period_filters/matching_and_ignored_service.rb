# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    class MatchingAndIgnoredService < BaseService
      Result = BaseResult[:matching_filters, :ignored_filters]

      def initialize(target_filter:)
        @target_filter = target_filter
        super
      end

      def call
        result.matching_filters = target_filter.filter_values(target_filter.selected_filter)

        result.ignored_filters = MinimizeIgnoredFiltersService.call(ignored_filters: preceding_filters).ignored_filters

        result
      end

      private

      attr_reader :target_filter

      def other_filters
        @other_filters ||= target_filter.filters.reject { it.id == target_filter.selected_filter.id }
      end

      # An event matching several filters is billed on the one EventMatchingService picks, so the
      # selected filter ignores every overlapping filter taking precedence over it.
      def preceding_filters
        selected_precedence = target_filter.filter_precedence(target_filter.selected_filter)

        # Overlap first: a segment's precedence is a new array per call, and few filters overlap.
        other_filters.filter_map do |filter|
          child = target_filter.filter_values(filter)
          next unless overlapping?(child)
          next child if (target_filter.filter_precedence(filter) <=> selected_precedence).negative?

          # A filter priced from inside the window can only take precedence over the events from then on.
          from = target_filter.priced_from_within(filter)
          next unless from && (target_filter.filter_precedence(filter, at: from) <=> selected_precedence).negative?

          IgnoredFilter.from(child, from)
        end
      end

      def overlapping?(child)
        child.each_pair do |key, values|
          selected_values = result.matching_filters[key]
          return false if selected_values && !values.intersect?(selected_values)
        end

        true
      end
    end
  end
end
