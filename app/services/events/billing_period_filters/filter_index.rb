# frozen_string_literal: true

module Events
  module BillingPeriodFilters
    # Charges and products can hold thousands of filters, and billing matches every distinct event
    # combination and every segment against them. Testing each filter makes that quadratic, so
    # filters are bucketed by their values: a lookup only tests the filters of the matching buckets,
    # and returns them in the order of `target_filter.filters`.
    class FilterIndex
      # A product keeps its index for every segment, so it holds no segment.
      def initialize(target_filter)
        @billable_metric = target_filter.billable_metric
        @filters = target_filter.filters
        @values = filters.map { |filter| target_filter.filter_values(filter) }
      end

      # An event matches a filter when every key of the filter is a property of the event whose
      # value, as a string, is one the filter allows.
      def matching_filters(properties)
        # Most charges have no filters: their events skip the metric keys lookup, and may have no properties.
        return [] if filters.empty?

        properties = (properties || {}).slice(*metric_keys)

        candidates = event_buckets.flat_map do |key, buckets|
          properties.key?(key) ? buckets.fetch(properties[key].to_s, []) : []
        end

        sorted_positions(candidates).filter_map do |position|
          filters[position] if event_values[position].all? { |key, allowed| properties.key?(key) && allowed.include?(properties[key].to_s) }
        end
      end

      # Filters an event could match together with a filter allowing `selected_values`: on every key
      # both constrain, they allow a common value.
      def overlapping_filters(selected_values)
        sorted_positions(overlap_candidates(selected_values)).filter_map do |position|
          filters[position] if overlapping?(values[position], selected_values)
        end
      end

      private

      attr_reader :billable_metric, :filters, :values

      def metric_keys
        @metric_keys ||= if billable_metric.association_cached?(:filters)
          billable_metric.filters.map(&:key)
        else
          billable_metric.filters.pluck(:key)
        end
      end

      def event_values
        @event_values ||= values.map { |filter_values| filter_values.transform_values { |allowed| allowed.map(&:to_s) } }
      end

      def sorted_positions(positions)
        positions.uniq.sort
      end

      # Each filter is indexed on its key holding the most distinct values across the filters, which
      # gives the smallest buckets. A matching event has a property for every key of the filter, so
      # looking up each indexed key finds it.
      def event_buckets
        @event_buckets ||= begin
          cardinality = key_cardinality(event_values)

          event_values.each_with_index.with_object({}) do |(filter_values, position), buckets|
            key = filter_values.keys.max_by { cardinality[it] }
            by_value = (buckets[key] ||= {})
            filter_values[key].each { |value| (by_value[value] ||= []) << position }
          end
        end
      end

      # A filter overlaps the selected one when it does not constrain a selected key, or allows one of
      # its selected values: on the selected key with the fewest such filters, they are the candidates.
      def overlap_candidates(selected_values)
        return (0...filters.size).to_a if selected_values.empty?

        selected_values.map do |key, selected|
          unconstrained_positions(key) + selected.flat_map { overlap_buckets(key).fetch(it, []) }
        end.min_by(&:size)
      end

      def overlap_buckets(key)
        @overlap_buckets ||= {}
        @overlap_buckets[key] ||= values.each_with_index.with_object({}) do |(filter_values, position), buckets|
          filter_values[key]&.each { |value| (buckets[value] ||= []) << position }
        end
      end

      def unconstrained_positions(key)
        @unconstrained_positions ||= {}
        @unconstrained_positions[key] ||= values.each_index.reject { values[it].key?(key) }
      end

      def overlapping?(filter_values, selected_values)
        filter_values.all? do |key, allowed|
          selected = selected_values[key]
          selected.nil? || allowed.intersect?(selected)
        end
      end

      def key_cardinality(all_values)
        all_values.each_with_object(Hash.new { |hash, key| hash[key] = {} }) do |filter_values, distinct|
          filter_values.each { |key, allowed| allowed.each { distinct[key][it] = true } }
        end.transform_values(&:size)
      end
    end
  end
end
