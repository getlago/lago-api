# frozen_string_literal: true

module RealtimeUsage
  module Reports
    # A bucket's dimension is the winner of its matched filters by the static precedence billing falls
    # back to; billing ranks a segment's priced filters first, so overlapping filters can split differently.
    class ProductDimensionKey < DimensionKey
      # FilterPrecedence ranks a filter on its values, which a deleted filter only has discarded.
      Filter = Struct.new(:id, :created_at, :to_h_with_all_values, :to_h) do
        include FilterPrecedence
      end

      # matched_filter_ids are the sets as the buckets write them: sorted ids joined by commas.
      def self.build(organization:, matched_filter_ids:)
        filters = load_filters(organization, matched_filter_ids.flat_map { it.split(",") }.uniq)

        sets = matched_filter_ids.each_with_object({}) do |matched_ids, parts|
          winner = matched_ids.split(",").filter_map { filters[it] }.min_by(&:precedence)
          parts[matched_ids] = winner.to_h if winner
        end

        new(filters: sets)
      end

      # Buckets outlive their filters, so a filter keeps the values of its last update (which discards
      # the previous ones before creating the next), discarded or not.
      def self.load_filters(organization, filter_ids)
        values = ProductFilterValue.with_discarded
          .where(organization_id: organization.id, product_filter_id: filter_ids)
          .includes(:billable_metric_filter)
          .group_by(&:product_filter_id)

        ProductFilter.with_discarded.where(organization_id: organization.id, id: filter_ids).to_h do |filter|
          filter_values = values.fetch(filter.id, [])
          last_created_at = filter_values.map(&:created_at).max
          current = filter_values.select { it.deleted_at.nil? || it.deleted_at > last_created_at }

          [filter.id, Filter.new(filter.id, filter.created_at, values_by_key(current, all: true), values_by_key(current, all: false))]
        end
      end

      def self.values_by_key(filter_values, all:)
        filter_values.each_with_object({}) do |filter_value, result|
          metric_filter = filter_value.billable_metric_filter
          key_values = if !filter_value.value.nil?
            [filter_value.value]
          elsif all
            metric_filter.values
          else
            [ChargeFilterValue::ALL_FILTER_VALUES]
          end

          (result[metric_filter.key] ||= []).concat(key_values)
        end.freeze
      end
      private_class_method :load_filters, :values_by_key

      private

      def column
        "matched_filter_ids"
      end
    end
  end
end
