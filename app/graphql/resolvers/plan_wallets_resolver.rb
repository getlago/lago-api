# frozen_string_literal: true

module Resolvers
  class PlanWalletsResolver < Resolvers::BaseResolver
    include RequiresProductCatalog
    include RequiresCatalogWallets
    include AuthenticableApiUser
    include RequiredOrganization

    REQUIRED_PERMISSION = "plans:view"

    description "Query the wallet templates of a catalog plan"

    argument :plan_id, ID, required: true, description: "Unique ID of the catalog plan"

    argument :limit, Integer, required: false
    argument :page, Integer, required: false

    type Types::PlanWallets::Object.collection_type, null: false

    def resolve(plan_id:, page: nil, limit: nil)
      plan = current_organization.catalog_plans.find_by(id: plan_id)

      if plan
        ::PlanWalletsQuery.call(
          organization: current_organization,
          filters: {plan_id: plan.id},
          pagination: {page:, limit:}
        ).plan_wallets.reorder(::CursorPagination::DEFAULT_SORT).preload(::V2::WalletScope::SELECTORS_PRELOAD)
      else
        not_found_error(resource: "plan")
      end
    end
  end
end
