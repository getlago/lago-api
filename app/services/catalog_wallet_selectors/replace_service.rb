# frozen_string_literal: true

module CatalogWalletSelectors
  class ReplaceService < BaseService
    Result = BaseResult[:selectors, :scope_changed]

    TARGET_COLUMNS = %i[selector_type fee_type product_id product_filter_id].freeze

    def initialize(wallet:, scope:)
      @wallet = wallet
      @scope = scope
      super
    end

    def call
      return result.not_found_failure!(resource: "wallet") unless wallet

      validation = ValidateScopeService.call(scope:)
      return result.fail_with_error!(validation.error) unless validation.success?

      @entries = validation.entries
      targets = resolve_targets

      ActiveRecord::Base.transaction do
        existing = wallet.selectors.index_by { |selector| selector.attributes.symbolize_keys.slice(*TARGET_COLUMNS) }
        removed = existing.except(*targets.keys)
        removed.each_value(&:destroy!)
        result.scope_changed = removed.any?

        targets.each do |target, with_product_filters|
          selector = existing[target] || wallet.selectors.new(organization:, **target)
          selector.update!(with_product_filters:)
          result.scope_changed = true if selector.saved_changes?
        end
      end

      wallet.selectors.reset
      result.selectors = wallet.selectors
      result
    rescue ActiveRecord::RecordInvalid => e
      result.record_validation_failure!(record: e.record)
    rescue BaseService::FailedResult => e
      e.result
    end

    private

    attr_reader :wallet, :scope, :entries

    delegate :organization, to: :wallet

    def resolve_targets
      entries.each_with_object({}) do |entry, targets|
        target = TARGET_COLUMNS.index_with(nil).merge(selector_type: entry.selector_type, **target_columns(entry))
        targets[target] = targets.fetch(target, false) || entry.with_product_filters
      end
    end

    def target_columns(entry)
      case entry.selector_type
      when "fee_type"
        {fee_type: entry.fee_type}
      when "product"
        {product_id: product_id_of(entry)}
      when "product_filters"
        {product_filter_id: product_filter_id_of(entry)}
      end
    end

    def product_id_of(entry)
      product_ids[entry.product_code] || refuse_entry!(entry.index, :product_code, "product_not_found")
    end

    def product_filter_id_of(entry)
      filter_ids[[product_id_of(entry), entry.product_filter_code]] ||
        refuse_entry!(entry.index, :product_filter_codes, "product_filter_not_found")
    end

    def product_ids
      @product_ids ||= organization.products
        .where(code: entries.filter_map(&:product_code))
        .pluck(:code, :id).to_h
    end

    # A filter code is unique inside its product only.
    def filter_ids
      @filter_ids ||= organization.product_filters
        .where(product_id: product_ids.values, code: entries.filter_map(&:product_filter_code))
        .pluck(:product_id, :code, :id)
        .to_h { |product_id, code, id| [[product_id, code], id] }
    end

    def refuse_entry!(index, field, error_code)
      result.single_validation_failure!(field: ValidationFailure.item_field(:scope, index, field), error_code:)
        .raise_if_error!
    end
  end
end
