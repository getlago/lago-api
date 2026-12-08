# frozen_string_literal: true

module Entitlement
  # Sets one privilege value of a feature already granted to a catalog plan. It never grants the feature.
  # The write, its limit and its events are those of the merge: a changed value gets a plan_entitlement.updated
  # activity log and webhook with the entitlement_events flag, and nothing without it.
  class PlanEntitlementValueUpdateService < BaseService
    include ::Entitlement::Concerns::OwnerLockConcern

    Result = BaseResult[:entitlement]

    def initialize(plan:, feature_code:, privilege_code:, value:)
      @plan = plan
      @feature_code = feature_code
      @privilege_code = privilege_code
      @value = value
      super
    end

    # lock_plan! answers not found plan for a nil or discarded plan.
    def call
      ActiveRecord::Base.transaction do
        lock_plan!(plan)
        entitlement = find_entitlement!

        merge = ::Entitlement::PlanEntitlementsUpdateService.call!(
          organization: plan.organization,
          plan:,
          entitlements_params: {feature_code => {privilege_code => value}},
          partial: true
        )
        result.entitlement = merge.entitlements.find { it.id == entitlement.id }
      end

      result
    rescue BaseService::FailedResult => e
      result.fail_with_error!(at_request_fields(e))
    end

    private

    attr_reader :plan, :feature_code, :privilege_code, :value

    # Checked under the lock, before the merge, which would grant a missing feature and read a privilege of another
    # feature as its own entry. The same kept-feature join as the v2 plan entitlements controller.
    def find_entitlement!
      entitlement = plan.entitlements.joins(:feature).includes(:feature).find_by(entitlement_features: {code: feature_code})
      result.not_found_failure!(resource: "feature").raise_if_error! unless entitlement
      result.not_found_failure!(resource: "privilege").raise_if_error! unless entitlement.feature.privileges.exists?(code: privilege_code)

      entitlement
    end

    # The merge reports on the entry of its body: here the value is the body, and the feature is the request.
    def at_request_fields(error)
      return error unless error.is_a?(BaseService::ValidationFailure)

      feature_path = :"entitlements.#{feature_code}"
      value_path = :"#{feature_path}.#{privilege_code}"

      error.remap(result) do |field|
        case field.to_sym
        when value_path then :value
        when feature_path then :base
        else field
        end
      end
    end
  end
end
