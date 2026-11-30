# frozen_string_literal: true

module V2
  class PlanEntitlementSerializer < ModelSerializer
    timestamps :created_at, :updated_at, :deleted_at

    def serialize
      {
        lago_id: model.id,
        plan_code: model.catalog_plan&.code,
        feature_code:,
        values:
      }
    end

    private

    # The feature of a deleted entitlement can be discarded with it, and `Entitlement#feature` hides discarded
    # features on purpose, so the caller passes its code in `feature_code`. A job enqueued before the feature
    # was deleted has no such option, so it reads the discarded feature itself.
    def feature_code
      options[:feature_code] || model.feature&.code || discarded_feature_code
    end

    def discarded_feature_code
      ::Entitlement::Feature.with_discarded
        .find_by(id: model.entitlement_feature_id, organization_id: model.organization_id)&.code
    end

    # A deleted entitlement is rendered with the values it had before the delete, which the caller passes in
    # `values`: they are discarded with it.
    def values
      options[:values] || kept_values
    end

    # Newest privilege first, ties by privilege id, as Feature#ordered_privileges, so that the order does not
    # depend on when each value was written. Sorted in Ruby so that a preloaded association is not queried again.
    def kept_values
      model.values.select(&:privilege)
        .sort { |a, b| [b.privilege.created_at, a.privilege.id] <=> [a.privilege.created_at, b.privilege.id] }
        .map do |entitlement_value|
          privilege = entitlement_value.privilege

          {
            privilege_code: privilege.code,
            value: Utils::Entitlement.cast_value(entitlement_value.value, privilege.value_type)
          }
        end
    end
  end
end
