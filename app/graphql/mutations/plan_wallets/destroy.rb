# frozen_string_literal: true

module Mutations
  module PlanWallets
    class Destroy < BaseMutation
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:update"

      graphql_name "DestroyPlanWallet"
      description "Deletes a wallet template of a catalog plan, with its credit allocations and alerts"

      argument :id, ID, required: true

      type Types::PlanWallets::Object

      def resolve(id:)
        result = ::PlanWallets::DestroyService.call(plan_wallet: ::PlanWallet.where(organization: current_organization).find_by(id:))

        result.success? ? result.plan_wallet : result_error(result)
      end
    end
  end
end
