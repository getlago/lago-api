# frozen_string_literal: true

module Mutations
  module PlanWallets
    module CreditAllocations
      class Create < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "plans:update"

        graphql_name "CreatePlanWalletCreditAllocation"
        description "Adds a credit allocation to a wallet template of a catalog plan"

        input_object_class Types::CatalogWallets::CreditAllocations::CreateInput
        argument :plan_wallet_id, ID, required: true

        type Types::CatalogWallets::CreditAllocations::Object

        def resolve(plan_wallet_id:, **args)
          plan_wallet = ::PlanWallet.where(organization: current_organization).find_by(id: plan_wallet_id)

          # The service would answer on `wallet`; REST answers on `plan_wallet`.
          if plan_wallet
            result = ::CatalogWalletCreditAllocations::CreateService.call(plan_wallet:, params: args)

            result.success? ? result.credit_allocation : result_error(result)
          else
            not_found_error(resource: "plan_wallet")
          end
        end
      end
    end
  end
end
