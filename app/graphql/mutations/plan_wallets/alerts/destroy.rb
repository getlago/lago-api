# frozen_string_literal: true

module Mutations
  module PlanWallets
    module Alerts
      class Destroy < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "plans:update"

        graphql_name "DestroyPlanWalletAlert"
        description "Deletes an alert of a wallet template, with its thresholds"

        argument :id, ID, required: true

        type Types::CatalogWallets::Alerts::Object

        def resolve(id:)
          result = ::UsageMonitoring::CatalogWalletAlerts::DestroyService.call(
            alert: ::UsageMonitoring::PlanWalletAlert.where(organization: current_organization).find_by(id:)
          )

          result.success? ? result.alert : result_error(result)
        end
      end
    end
  end
end
