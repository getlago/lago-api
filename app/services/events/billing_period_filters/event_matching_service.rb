# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    class EventMatchingService < BaseService
      Result = BaseResult[:matching_filters, :filter]

      def initialize(target_filter:, event:)
        @target_filter = target_filter
        @event = event

        super
      end

      def call
        matching_filters = target_filter.filter_index.matching_filters(event.properties)

        result.matching_filters = matching_filters
        result.filter = matching_filters.min_by { |filter| target_filter.filter_precedence(filter, at: event.timestamp) }
        result
      end

      private

      attr_reader :target_filter, :event
    end
  end
end
