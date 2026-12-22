# frozen_string_literal: true

module Mutations
  module PlanWallets
    module Alerts
      class Create < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "plans:update"

        graphql_name "CreatePlanWalletAlert"
        description "Adds an alert to a wallet template of a catalog plan"

        input_object_class Types::CatalogWallets::Alerts::CreateInput
        argument :plan_wallet_id, ID, required: true

        type Types::CatalogWallets::Alerts::Object

        def resolve(plan_wallet_id:, **args)
          plan_wallet = ::PlanWallet.where(organization: current_organization).find_by(id: plan_wallet_id)

          # The service would answer on `wallet`; REST answers on `plan_wallet`.
          if plan_wallet
            result = ::UsageMonitoring::CatalogWalletAlerts::CreateService.call(
              plan_wallet:,
              params: args.merge(thresholds: args[:thresholds].map(&:to_h))
            )

            result.success? ? result.alert : result_error(result)
          else
            not_found_error(resource: "plan_wallet")
          end
        end
      end
    end
  end
end
