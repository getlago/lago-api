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
    argument :search_term, String, required: false

    type Types::PlanWallets::Object.collection_type, null: false

    def resolve(plan_id:, page: nil, limit: nil, search_term: nil)
      plan = current_organization.catalog_plans.find_by(id: plan_id)

      if plan
        ::PlanWalletsQuery.call(
          organization: current_organization,
          filters: {plan_id: plan.id},
          pagination: {page:, limit:},
          search_term:
        ).plan_wallets.preload(::V2::WalletScope::SELECTORS_PRELOAD)
      else
        not_found_error(resource: "plan")
      end
    end
  end
end
