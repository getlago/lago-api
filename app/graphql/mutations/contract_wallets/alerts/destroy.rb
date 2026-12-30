# frozen_string_literal: true

module Mutations
  module ContractWallets
    module Alerts
      class Destroy < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "contracts:update"

        graphql_name "DestroyContractWalletAlert"
        description "Deletes an alert of a contract wallet, with its thresholds"

        argument :id, ID, required: true

        type Types::CatalogWallets::Alerts::Object

        def resolve(id:)
          result = ::UsageMonitoring::CatalogWalletAlerts::DestroyService.call(
            alert: ::UsageMonitoring::CatalogWalletAlert.where(organization: current_organization).find_by(id:)
          )

          result.success? ? result.alert : result_error(result)
        end
      end
    end
  end
end
