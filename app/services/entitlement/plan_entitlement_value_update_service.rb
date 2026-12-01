# frozen_string_literal: true

module Entitlement
  # Sets one privilege value of a feature already granted to a catalog plan. It never grants the feature.
  # A catalog plan gets no plan.updated event: with the entitlement_events flag, a changed value gets a
  # plan_entitlement.updated activity log and webhook, and without it nothing is sent.
  class PlanEntitlementValueUpdateService < BaseService
    include ::Entitlement::Concerns::OwnerLockConcern
    include ::Entitlement::Concerns::CreateOrUpdateConcern
    include ::Entitlement::Concerns::EntryPathConcern
    include ::Entitlement::Concerns::PlanEntitlementEventsConcern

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
        write_value
      end

      result
    rescue ActiveRecord::RecordNotUnique => e
      unique_index_failure!(e, CATALOG_PLAN_UNIQUE_INDEXES)
    rescue BaseService::FailedResult => e
      result.fail_with_error!(e)
    end

    private

    attr_reader :plan, :feature_code, :privilege_code, :value

    # Everything is read again under the lock: an entitlement or a feature discarded since the caller's lookup
    # answers not found feature. lock! reloads the catalog plan, which clears the query cache.
    def write_value
      entitlement = find_entitlement
      result.not_found_failure!(resource: "feature").raise_if_error! unless entitlement

      privilege = entitlement.feature.privileges.find_by(code: privilege_code)
      result.not_found_failure!(resource: "privilege").raise_if_error! unless privilege

      new_value = validate_value(value, privilege, path: :value)
      entitlement_value = entitlement.values.find { it.entitlement_privilege_id == privilege.id }

      # A value equal once cast keeps its stored form: rewriting a legacy "t" as "true" would be a change.
      # A nil value is never the same as a stored one: it reaches the model validation.
      if entitlement_value &&
          Utils::Entitlement.same_value?(privilege.value_type, entitlement_value.read_attribute(:value), new_value)
        result.entitlement = entitlement
      else
        save_entitlement_value(entitlement, privilege, entitlement_value, new_value)
      end
    end

    def save_entitlement_value(entitlement, privilege, entitlement_value, new_value)
      events = catalog_plan_entitlement_events?(plan.organization)
      values_before = render_plan_entitlement_values(entitlement) if events

      save_value_at!(:value) do
        if entitlement_value
          entitlement_value.update!(value: new_value)
        else
          # Validated before the limit is counted: an invalid body answers its own error, not too_many_values.
          record = EntitlementValue.new(organization: plan.organization, entitlement:, privilege:, value: new_value)
          record.validate!
          check_values_limit!(entitlement)
          record.save!
        end
      end
      # Its values are its content: its updated_at tells API and webhook clients they changed.
      Entitlement.where(id: entitlement.id).touch_all # rubocop:disable Rails/SkipsModelValidations

      result.entitlement = reload_plan_entitlement(entitlement.id)
      send_plan_entitlement_updated_events(result.entitlement, values_before) if events
    end

    # Counted under the lock. Only a new value can raise the count: an update of an existing one is never refused.
    def check_values_limit!(entitlement)
      max = ::Entitlement::PlanEntitlementsUpdateService::MAX_CATALOG_PLAN_ENTITLEMENT_VALUES

      if entitlement.values.size >= max
        result.single_validation_failure!(field: :base, error_code: "too_many_values", meta: {max_items: max})
          .raise_if_error!
      end
    end

    # The same kept-feature join as the v2 plan entitlements controller.
    def find_entitlement
      plan.entitlements.joins(:feature)
        .preload(:catalog_plan, :feature, values: :privilege)
        .find_by(entitlement_features: {code: feature_code})
    end
  end
end
