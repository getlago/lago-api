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

      type Types::Entitlement::PlanEntitlementObject.collection_type, null: false

      # Bounded by the entitlement limit of a catalog plan: returned whole, as the REST v2 index.
      # The join drops the entitlements of a discarded feature.
      def resolve(catalog_plan_id:)
        catalog_plan = current_organization.catalog_plans.find(catalog_plan_id)

        entitlements = catalog_plan.entitlements.joins(:feature).includes(:feature, values: :privilege).newest_first.to_a

        # One page holding the whole list, so the collection metadata answers.
        Kaminari.paginate_array(entitlements).page(1).per([entitlements.size, 1].max)
      rescue ActiveRecord::RecordNotFound
        not_found_error(resource: "plan")
      end
    end
  end
end
