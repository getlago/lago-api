# frozen_string_literal: true

module Mutations
  module Entitlement
    class CreateOrUpdateCatalogPlanEntitlement < BaseMutation
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:update"

      graphql_name "CreateOrUpdateCatalogPlanEntitlement"
      description "Grants a feature to a catalog plan, or replaces the values of the feature it grants"

      argument :catalog_plan_id, ID, required: true
      argument :entitlement, Types::Entitlement::EntitlementInput, required: true

      type Types::Entitlement::PlanEntitlementObject

      def resolve(catalog_plan_id:, entitlement:)
        # A missing or discarded plan is answered not found (plan) by the service.
        catalog_plan = current_organization.catalog_plans.find_by(id: catalog_plan_id)
        feature_code = entitlement[:feature_code]
        privilege_codes = Array(entitlement[:privileges]).map(&:privilege_code)

        # A map keeps one value per privilege, so a repeated code is refused, as the REST v2 features endpoint does.
        repeated_index = privilege_codes.each_index.find { privilege_codes.index(privilege_codes[it]) != it }
        if repeated_index
          return validation_error(
            messages: {BaseService::ValidationFailure.item_field(:privileges, repeated_index, :privilege_code) => ["value_already_exist"]}
          )
        end

        # Omitted privileges are no values: a catalog plan refuses a nil map.
        privileges = Array(entitlement[:privileges]).to_h { [it.privilege_code, it.value] }

        result = ::Entitlement::PlanEntitlementsUpdateService.call(
          organization: current_organization,
          plan: catalog_plan,
          entitlements_params: {feature_code => privileges},
          partial: true,
          replace_values: true
        )

        return result.entitlements.find { it.feature.code == feature_code } if result.success?

        # The service keys a values limit on the REST v2 map (`entitlements.<code>`); this input names it `privileges`.
        if result.error.is_a?(BaseService::ValidationFailure)
          result.fail_with_error!(result.error.remap(result) { (it.to_s == "entitlements.#{feature_code}") ? :privileges : it })
        end

        result_error(result)
      end
    end
  end
end
