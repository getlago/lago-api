# frozen_string_literal: true

module RealtimeUsage
  module Reports
    # A product bucket holds every filter its events matched. Its dimension is the winner of that
    # set by the static precedence billing falls back to, so a page names an event once, with the
    # values and key a charge filter would have. Billing ranks a segment's priced filters first,
    # which can split overlapping filters differently from an invoice; the units per metric match.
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

      # Buckets outlive the filters they matched, so a deleted filter keeps the values it had when
      # it was deleted: an update discards the previous values before creating the next ones, so
      # those are the values kept, or discarded after the last one was created. A value on
      # every value of its key is written as a charge filter writes it, which its name reads as.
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
