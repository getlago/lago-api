# frozen_string_literal: true

module Mutations
  module Entitlement
    class UpdateContractEntitlement < BaseMutation
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "UpdateContractEntitlement"
      description "Sets the whole value set of one feature on a contract: a privilege left out no longer applies"

      argument :contract_id, ID, required: true
      argument :entitlement, Types::Entitlement::EntitlementInput, required: true

      type Types::Entitlement::ContractEntitlementObject

      def resolve(contract_id:, entitlement:)
        contract = current_organization.contracts.find_by(id: contract_id)
        feature_code = entitlement[:feature_code]
        privilege_params = entitlement[:privileges]&.map { [it.privilege_code, it.value] }.to_h

        result = ::Entitlement::ContractEntitlementUpdateService.call(
          contract:,
          entitlements_params: {feature_code => privilege_params},
          partial: false
        )

        result.success? ? result.entitlements.find { it.code == feature_code } : result_error(result)
      end
    end
  end
end
