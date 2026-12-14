# frozen_string_literal: true

module ProductFilters
  class ValidateValuesService < BaseService
    Result = BaseResult

    # NOTE: product_filter is the filter being updated.
    def initialize(product:, values_params:, product_filter: nil)
      @product = product
      @values_params = values_params
      @product_filter = product_filter
      super
    end

    def call
      if values_params.blank?
        return result.single_validation_failure!(field: :values, error_code: "value_is_mandatory")
      end

      requested_ids = values_params.map { it[:billable_metric_filter_id].to_s }.uniq
      known_ids = product.billable_metric.filters.where(id: requested_ids).ids.map(&:to_s)
      unknown_index = values_params.index { !known_ids.include?(it[:billable_metric_filter_id].to_s) }
      if unknown_index
        field = BaseService::ValidationFailure.item_field(:values, unknown_index, :billable_metric_filter)
        return result.single_validation_failure!(field:, error_code: "value_is_invalid")
      end

      # A key-only entry (no value) selects all configured values for the key,
      # so combining it with specific values for the same key is redundant.
      key_only_ids = values_params.select { it[:value].nil? }.map { it[:billable_metric_filter_id].to_s }
      specific_ids = values_params.reject { it[:value].nil? }.map { it[:billable_metric_filter_id].to_s }
      if key_only_ids.intersect?(specific_ids)
        return result.single_validation_failure!(field: :values, error_code: "key_only_conflicts_with_values")
      end

      if duplicate_value_set?
        return result.single_validation_failure!(field: :values, error_code: "value_already_exist")
      end

      result
    end

    private

    attr_reader :product, :values_params, :product_filter

    def duplicate_value_set?
      other_filter_ids = product.filters.where.not(id: product_filter&.id).unscope(:order).select(:id)

      ProductFilterValue.unscope(:order)
        .where(product_filter_id: other_filter_ids)
        .group(:product_filter_id)
        .having(Arel.sql(same_value_set_sql(normalized(values_params))))
        .exists?
    end

    # A filter holds the submitted set when it has as many values and all of them are submitted.
    def same_value_set_sql(submitted)
      pairs = submitted.uniq
      pair = "(product_filter_values.billable_metric_filter_id = ? AND COALESCE(product_filter_values.value, '') = ?)"

      ProductFilterValue.sanitize_sql_array([
        "COUNT(*) = ? AND COUNT(*) FILTER (WHERE #{Array.new(pairs.size, pair).join(" OR ")}) = ?",
        submitted.size, *pairs.flatten, submitted.size
      ])
    end

    def normalized(entries)
      entries.map { [it[:billable_metric_filter_id].to_s, it[:value].to_s] }.sort
    end
  end
end
