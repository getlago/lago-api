# frozen_string_literal: true

module Mutations
  module PlanWallets
    class Update < BaseMutation
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:update"

      graphql_name "UpdatePlanWallet"
      description "Updates a wallet template of a catalog plan"

      input_object_class Types::PlanWallets::UpdateInput
      type Types::PlanWallets::Object

      def resolve(id:, **args)
        args[:scope] = args[:scope]&.map(&:to_h) if args.key?(:scope)

        result = ::PlanWallets::UpdateService.call(
          plan_wallet: ::PlanWallet.where(organization: current_organization).find_by(id:),
          params: args
        )

        result.success? ? result.plan_wallet : result_error(result)
      end
    end
  end
end
