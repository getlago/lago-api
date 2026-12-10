# frozen_string_literal: true

module Entitlement
  # Grants one feature with pinned privilege values to a contract (REST): a feature its catalog plan lacks, or a plan
  # feature removed earlier for the contract, which gets its plan values back. A feature that already applies is
  # refused. The locks, the limits and the events are those of ContractEntitlementUpdateService.
  class ContractEntitlementGrantService < BaseService
    # entitlement: the feature as it applies to the contract after the write.
    Result = BaseResult[:entitlement]

    # values: a list of {privilege_code:, value:} with string or symbol keys, or nil for none.
    def initialize(contract:, feature_code:, values:)
      @contract = contract
      @feature_code = code_string(feature_code)
      @values = values
      super
    end

    # The update checks that the feature does not apply yet under its own locks: a plan grant does not lock the
    # contract, so a check before them could grant a feature that a plan grant made apply meanwhile.
    def call
      return result.not_found_failure!(resource: "contract") unless contract

      errors = request_errors
      return result.validation_failure!(errors:) if errors

      result.entitlement = ContractEntitlementUpdateService.call!(
        contract:,
        entitlements_params: {feature_code => items.to_h { [it[:privilege_code], it[:value]] }},
        pinned: true,
        require_unapplied_features: true
      ).entitlements.find { it.code == feature_code }
      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(at_request_fields(e))
    end

    private

    attr_reader :contract, :feature_code, :values

    def items
      @items ||= Array(values).map do |item|
        {privilege_code: code_string(read_key(item, :privilege_code)), value: read_key(item, :value)}
      end
    end

    def read_key(item, key)
      item.key?(key) ? item[key] : item[key.to_s]
    end

    # A JSON number is a code too: the update indexes features and privileges by their string code.
    def code_string(code)
      (code.nil? || code.is_a?(String)) ? code : code.to_s
    end

    # Checked before the update, which keeps one value per privilege code, answers a nil privilege code with a not
    # found privilege and reports on its own paths. The first failure is reported: feature_code, a missing field, a
    # repeat.
    def request_errors
      return {feature_code: ["value_is_mandatory"]} if feature_code.blank?

      items.each_with_index do |item, index|
        return {item_field(index, :privilege_code) => ["value_is_mandatory"]} if item[:privilege_code].blank?
        return {item_field(index, :value) => ["value_is_mandatory"]} if item[:value].nil?
      end

      seen = Set.new
      repeated_index = items.each_index.find { !seen.add?(items[it][:privilege_code]) }
      if repeated_index
        {item_field(repeated_index, :privilege_code) => ["value_already_exist"]}
      end
    end

    # The update reports on the entry of its body (entitlements.<feature>[.<privilege>]), and on feature for a feature
    # that applies or its unique index: here they are the request's feature_code, values and values[n].value.
    def at_request_fields(error)
      return error unless error.is_a?(BaseService::ValidationFailure)

      feature_path = :"entitlements.#{feature_code}"
      value_paths = items.each_with_index.to_h { |item, index| [:"#{feature_path}.#{item[:privilege_code]}", item_field(index, :value)] }

      error.remap(result) do |field|
        key = field.to_sym
        if value_paths.key?(key)
          value_paths[key]
        elsif key == feature_path
          :values
        elsif key == :feature
          :feature_code
        else
          field
        end
      end
    end

    def item_field(index, field)
      BaseService::ValidationFailure.item_field(:values, index, field)
    end
  end
end
