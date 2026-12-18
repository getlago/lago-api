# frozen_string_literal: true

module Mutations
  module PlanWallets
    class Create < BaseMutation
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:update"

      graphql_name "CreatePlanWallet"
      description "Adds a wallet template to a catalog plan"

      input_object_class Types::PlanWallets::CreateInput
      type Types::PlanWallets::Object

      def resolve(plan_id:, **args)
        args[:scope] = args[:scope]&.map(&:to_h) if args.key?(:scope)

        result = ::PlanWallets::CreateService.call(
          catalog_plan: current_organization.catalog_plans.find_by(id: plan_id),
          params: args
        )

        result.success? ? result.plan_wallet : result_error(result)
      end
    end
  end
end
