# frozen_string_literal: true

module Resolvers
  module PlanWallets
    class CreditAllocationsResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:view"

      description "Query the credit allocations of a wallet template of a catalog plan"

      argument :plan_wallet_id, ID, required: true, description: "Unique ID of the wallet template"

      argument :limit, Integer, required: false
      argument :page, Integer, required: false
      argument :search_term, String, required: false

      type Types::CatalogWallets::CreditAllocations::Object.collection_type, null: false

      def resolve(plan_wallet_id:, page: nil, limit: nil, search_term: nil)
        plan_wallet = ::PlanWallet.where(organization: current_organization).find_by(id: plan_wallet_id)

        if plan_wallet
          ::PlanWalletCreditAllocationsQuery.call(
            organization: current_organization,
            filters: {plan_wallet_id: plan_wallet.id},
            pagination: {page:, limit:},
            search_term:
          ).credit_allocations
        else
          not_found_error(resource: "plan_wallet")
        end
      end
    end
  end
end
