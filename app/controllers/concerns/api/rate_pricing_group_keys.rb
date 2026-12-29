# frozen_string_literal: true

module Api
  module RatePricingGroupKeys
    extend ActiveSupport::Concern

    class_methods do
      # The path identifies the rate in the request, including rates nested in a list.
      def rejects_rate_pricing_group_keys(root, *path, only:)
        before_action(only:) do
          fields = rate_property_fields(params[root], [*path, :rate_properties, :pricing_group_keys])
          validation_errors(errors: fields.index_with { ["not_allowed_on_rate"] }) if fields.any?
        end
      end
    end

    private

    def rate_property_fields(input, path, prefix = nil)
      if input.is_a?(Array)
        return input.each_with_index.flat_map { |item, index| rate_property_fields(item, path, "#{prefix}[#{index}]") }
      end

      key, *remaining = path
      return [] unless input.is_a?(ActionController::Parameters) && input.key?(key)

      field = [prefix, key].compact.join(".")
      remaining.empty? ? [field] : rate_property_fields(input[key], remaining, field)
    end
  end
end
