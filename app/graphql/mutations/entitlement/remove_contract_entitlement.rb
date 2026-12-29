# frozen_string_literal: true

module Mutations
  module Entitlement
    class RemoveContractEntitlement < BaseMutation
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "RemoveContractEntitlement"
      description "Removes a feature entitlement from a contract"

      argument :contract_id, ID, required: true
      argument :feature_code, String, required: true

      field :feature_code, String

      def resolve(**args)
        contract = current_organization.contracts.find_by(id: args[:contract_id])

        result = ::Entitlement::ContractFeatureRemoveService.call(contract:, feature_code: args[:feature_code])

        result.success? ? {feature_code: result.feature_code} : result_error(result)
      end
    end
  end
end
