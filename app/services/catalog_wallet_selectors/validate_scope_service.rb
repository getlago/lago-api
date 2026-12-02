# frozen_string_literal: true

module CatalogWalletSelectors
  class ValidateScopeService < BaseService
    Result = BaseResult[:entries]

    SCOPE_FIELDS = %w[type product_code product_filter_codes with_product_filters fee_types].freeze
    PRODUCT_FIELDS = %w[product_code with_product_filters product_filter_codes].freeze

    Entry = Data.define(:index, :selector_type, :fee_type, :product_code, :product_filter_code, :with_product_filters)

    def initialize(scope:)
      @scope = scope
      super
    end

    def call
      refuse!(:scope, "value_is_invalid") unless scope.is_a?(Array)

      result.entries = scope.each_with_index.flat_map { |raw, index| parse_entry(raw, index) }
      result
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :scope

    def parse_entry(raw, index)
      refuse_entry!(index, :base, "value_is_invalid") unless raw.is_a?(Hash)

      entry = raw.with_indifferent_access
      validate_fields!(entry, index)

      if entry[:fee_types].nil?
        product_entries(entry, index)
      else
        fee_type_entries(entry, index)
      end
    end

    def validate_fields!(entry, index)
      unknown = entry.keys - SCOPE_FIELDS
      refuse_entry!(index, unknown.first, "value_is_invalid") if unknown.any?

      if entry[:type] != "contract"
        refuse_entry!(index, :type, "value_is_invalid", {allowed_values: ["contract"]})
      end
    end

    def fee_type_entries(entry, index)
      fee_types = entry[:fee_types]
      if PRODUCT_FIELDS.any? { !entry[it].nil? } || !fee_types.is_a?(Array) || fee_types.empty?
        refuse_entry!(index, :fee_types, "value_is_invalid")
      end

      allowed = CatalogWalletSelector.fee_types.keys
      if fee_types.all? { allowed.include?(it) }
        fee_types.uniq.map { build_entry(index, "fee_type", fee_type: it) }
      else
        refuse_entry!(index, :fee_types, "value_is_invalid", {allowed_values: allowed})
      end
    end

    def product_entries(entry, index)
      product_code = entry[:product_code]
      codes = entry[:product_filter_codes]

      refuse_entry!(index, :product_code, "value_is_mandatory") if product_code.blank?
      refuse_entry!(index, :product_code, "value_is_invalid") unless product_code.is_a?(String)
      if (codes && !entry[:with_product_filters].nil?) || [nil, true, false].exclude?(entry[:with_product_filters])
        refuse_entry!(index, :with_product_filters, "value_is_invalid")
      end

      if codes.nil?
        [build_entry(index, "product", product_code:, with_product_filters: entry[:with_product_filters] == true)]
      else
        filter_entries(index, product_code, codes)
      end
    end

    def filter_entries(index, product_code, codes)
      if codes.is_a?(Array) && codes.present? && codes.all? { it.is_a?(String) && it.present? }
        codes.uniq.map { build_entry(index, "product_filters", product_code:, product_filter_code: it) }
      else
        refuse_entry!(index, :product_filter_codes, "value_is_invalid")
      end
    end

    def build_entry(index, selector_type, fee_type: nil, product_code: nil, product_filter_code: nil, with_product_filters: false)
      Entry.new(index:, selector_type:, fee_type:, product_code:, product_filter_code:, with_product_filters:)
    end

    def refuse_entry!(index, field, error_code, meta = {})
      refuse!(ValidationFailure.item_field(:scope, index, field), error_code, meta)
    end

    def refuse!(field, error_code, meta = {})
      result.single_validation_failure!(field:, error_code:, meta:).raise_if_error!
    end
  end
end
