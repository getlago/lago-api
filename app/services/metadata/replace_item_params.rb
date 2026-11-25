# frozen_string_literal: true

module Metadata
  module ReplaceItemParams
    private

    def malformed_metadata?(metadata)
      !metadata.nil? && !metadata.is_a?(Hash)
    end

    # The metadata record names its errors in sentences, on its own `value` column.
    def replace_metadata!(owner, metadata, partial: false)
      update_result = UpdateItemService.call(owner:, value: metadata&.transform_keys(&:to_s), partial:)
      unless update_result.success?
        result.single_validation_failure!(field: :metadata, error_code: "value_is_invalid").raise_if_error!
      end

      update_result.metadata_changed
    end
  end
end
