# frozen_string_literal: true

module Entitlement
  # Grants one feature, with its privilege values, to a catalog plan and keeps its other features. A feature already
  # granted is refused. The write, its limits and its events are those of the merge: a grant gets a
  # plan_entitlement.created activity log and webhook with the entitlement_events flag, and nothing without it.
  class PlanEntitlementGrantService < BaseService
    include ::Entitlement::Concerns::OwnerLockConcern

    Result = BaseResult[:entitlement]

    # values: a list of {privilege_code:, value:} with string or symbol keys, or nil for none.
    def initialize(plan:, feature_code:, values:)
      @plan = plan
      @feature_code = code_string(feature_code)
      @values = values
      super
    end

    # lock_plan! answers not found plan for a nil or discarded plan.
    def call
      errors = request_errors
      return result.validation_failure!(errors:) if errors

      ActiveRecord::Base.transaction do
        lock_plan!(plan)
        refuse_granted_feature!

        merge = ::Entitlement::PlanEntitlementsUpdateService.call!(
          organization: plan.organization,
          plan:,
          entitlements_params: {feature_code => items.to_h { [it[:privilege_code], it[:value]] }},
          partial: true
        )
        result.entitlement = merge.entitlements.find { it.feature.code == feature_code }
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(at_request_fields(e))
    end

    private

    attr_reader :plan, :feature_code, :values

    def items
      @items ||= Array(values).map do |item|
        {privilege_code: code_string(read_key(item, :privilege_code)), value: read_key(item, :value)}
      end
    end

    def read_key(item, key)
      item.key?(key) ? item[key] : item[key.to_s]
    end

    # A JSON number is a code too: the merge indexes features and privileges by their string code.
    def code_string(code)
      (code.nil? || code.is_a?(String)) ? code : code.to_s
    end

    # Checked before the merge, which keeps one value per privilege code, answers a nil privilege code with a not found
    # privilege and reports on its own paths. The first failure is reported: feature_code, a missing field, a repeat.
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

    # Checked under the lock: the merge would update the values of a granted feature. The join makes a discarded
    # feature not granted, and the default scope a discarded entitlement.
    def refuse_granted_feature!
      if plan.entitlements.for_feature_code(feature_code).exists?
        result.single_validation_failure!(field: :feature_code, error_code: "value_already_exist").raise_if_error!
      end
    end

    # The merge reports on the entry of its body (entitlements.<feature>[.<privilege>]), and on feature for its unique
    # index: here they are the request's feature_code, values and values[n].value.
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
