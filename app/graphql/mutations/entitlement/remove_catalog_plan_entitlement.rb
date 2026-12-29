# frozen_string_literal: true

module Mutations
  module Entitlement
    class RemoveCatalogPlanEntitlement < BaseMutation
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:update"

      graphql_name "RemoveCatalogPlanEntitlement"
      description "Removes a feature entitlement from a catalog plan"

      argument :catalog_plan_id, ID, required: true
      argument :feature_code, String, required: true

      field :feature_code, String

      def resolve(catalog_plan_id:, feature_code:)
        catalog_plan = current_organization.catalog_plans.find_by(id: catalog_plan_id)
        return not_found_error(resource: "plan") unless catalog_plan

        entitlement = catalog_plan.entitlements.for_feature_code(feature_code).first
        return not_found_error(resource: "feature") unless entitlement

        result = ::Entitlement::PlanEntitlementDestroyService.call(entitlement:)

        result.success? ? {feature_code: result.entitlement.feature.code} : result_error(result)
      end
    end
  end
end
