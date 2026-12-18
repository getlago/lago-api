# frozen_string_literal: true

module Mutations
  module ContractWallets
    module Alerts
      class Create < BaseMutation
        include RequiresProductCatalog
        include RequiresCatalogWallets
        include AuthenticableApiUser
        include RequiredOrganization

        REQUIRED_PERMISSION = "contracts:update"

        graphql_name "CreateContractWalletAlert"
        description "Adds an alert to a wallet of a contract"

        input_object_class Types::CatalogWallets::Alerts::CreateInput
        argument :contract_wallet_id, ID, required: true

        type Types::CatalogWallets::Alerts::Object

        def resolve(contract_wallet_id:, **args)
          contract_wallet = ::CatalogWallet.where(organization: current_organization).find_by(id: contract_wallet_id)

          # The service would answer on `wallet`; REST answers on `contract_wallet`.
          if contract_wallet
            result = ::UsageMonitoring::CatalogWalletAlerts::CreateService.call(
              catalog_wallet: contract_wallet,
              params: args.merge(thresholds: args[:thresholds].map(&:to_h))
            )

            result.success? ? result.alert : result_error(result)
          else
            not_found_error(resource: "contract_wallet")
          end
        end
      end
    end
  end
end
