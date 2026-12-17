# frozen_string_literal: true

module Resolvers
  module Entitlement
    class CatalogPlanEntitlementsResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:view"

      description "Query entitlements of a catalog plan"

      argument :catalog_plan_id, ID, required: true
      argument :limit, Integer, required: false
      argument :page, Integer, required: false

      type Types::Entitlement::PlanEntitlementObject.collection_type, null: false

      def resolve(catalog_plan_id:, page: nil, limit: nil)
        return validation_error(messages: {limit: ["value_is_out_of_range"]}) if limit && !limit.positive?

        catalog_plan = current_organization.catalog_plans.find(catalog_plan_id)

        result = ::Entitlement::PlanEntitlementsQuery.call(
          organization: current_organization,
          pagination: {page:, limit:},
          filters: {catalog_plan_id: catalog_plan.id}
        )

        result.entitlements
      rescue ActiveRecord::RecordNotFound
        not_found_error(resource: "plan")
      end
    end
  end
end
