# frozen_string_literal: true

module Mutations
  module ContractWallets
    module Alerts
      class Update < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "contracts:update"

        graphql_name "UpdateContractWalletAlert"
        description "Updates the name and the thresholds of an alert of a contract wallet"

        input_object_class Types::CatalogWallets::Alerts::UpdateInput
        type Types::CatalogWallets::Alerts::Object

        def resolve(id:, **args)
          args[:thresholds] = args[:thresholds]&.map(&:to_h) if args.key?(:thresholds)

          result = ::UsageMonitoring::CatalogWalletAlerts::UpdateService.call(
            alert: ::UsageMonitoring::CatalogWalletAlert.where(organization: current_organization).find_by(id:),
            params: args
          )

          result.success? ? result.alert : result_error(result)
        end
      end
    end
  end
end
