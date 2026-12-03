# frozen_string_literal: true

module CatalogWalletCreditAllocations
  class UpdateService < BaseService
    Result = BaseResult[:credit_allocation]

    activity_loggable(
      action: "contract_wallet_credit_allocation.updated",
      record: -> { credit_allocation }
    )

    def initialize(credit_allocation:, params:)
      @credit_allocation = credit_allocation
      @params = params.to_h.with_indifferent_access
      super
    end

    def call
      return result.not_found_failure!(resource: "credit_allocation") unless credit_allocation

      changed = changed_immutable_attributes
      return result.validation_failure!(errors: changed.index_with { ["value_cannot_be_changed"] }) if changed.any?

      validation = ValidateParamsService.call(catalog_wallet: credit_allocation.catalog_wallet, params:, credit_allocation:)
      return result.fail_with_error!(validation.error) unless validation.success?

      ActiveRecord::Base.transaction do
        lock_wallet(credit_allocation.catalog_wallet)
        return result unless result.success?

        credit_allocation.lock!
        return result.not_found_failure!(resource: "credit_allocation") if credit_allocation.discarded?

        credit_allocation.update!(validation.attributes)
        result.credit_allocation = credit_allocation
      end

      result
    rescue ActiveRecord::RecordInvalid => e
      record_failure!(e.record)
    end

    private

    attr_reader :credit_allocation, :params

    def changed_immutable_attributes
      immutable_values.select { |field, value| params.key?(field) && params[field] != value }.keys
    end

    def immutable_values
      {
        code: credit_allocation.code,
        trigger: credit_allocation.trigger,
        product_code: credit_allocation.product_code,
        product_filter_code: credit_allocation.product_filter_code
      }
    end
  end
end
