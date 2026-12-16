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

      # An event matching several filters is billed on the one EventMatchingService picks, so the
      # selected filter ignores every overlapping filter taking precedence over it.
      def preceding_filters
        selected_filter = target_filter.selected_filter
        selected_precedence = target_filter.filter_precedence(selected_filter)

        # Overlap first: a segment's precedence is a new array per call, and few filters overlap.
        target_filter.filter_index.overlapping_filters(result.matching_filters).filter_map do |filter|
          next if filter.id == selected_filter.id

          child = target_filter.filter_values(filter)
          windows = target_filter.precedence_windows(filter)
          next (child if (target_filter.filter_precedence(filter) <=> selected_precedence).negative?) unless windows

          # When a rank changes inside the window, the filter only takes precedence over the events of
          # the parts where it ranks before the selected one.
          preceding = windows.filter_map { |from, to, precedence, selected| [from, to] if (precedence <=> selected).negative? }
          next child if preceding.size == windows.size

          IgnoredFilter.within(child, preceding) if preceding.any?
        end
      end
    end
  end
end
