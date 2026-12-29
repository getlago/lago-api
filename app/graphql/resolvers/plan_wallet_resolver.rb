# frozen_string_literal: true

module Resolvers
  class PlanWalletResolver < Resolvers::BaseResolver
    include RequiresProductCatalog
    include RequiresCatalogWallets
    include AuthenticableApiUser
    include RequiredOrganization

    REQUIRED_PERMISSION = "plans:view"

    description "Query a single wallet template of a catalog plan"

    argument :id, ID, required: true, description: "Unique ID of the wallet template"

    type Types::PlanWallets::Object, null: true

    def resolve(id:)
      ::PlanWallet.where(organization: current_organization).find_by(id:) || not_found_error(resource: "plan_wallet")
    end
  end
end
