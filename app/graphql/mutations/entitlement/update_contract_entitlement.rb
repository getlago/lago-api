# frozen_string_literal: true

module Mutations
  module Entitlement
    class UpdateContractEntitlement < BaseMutation
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "UpdateContractEntitlement"
      description "Sets the whole value set of one feature on a contract: a null value removes the plan value, a privilege left out goes back to the plan value"

      argument :contract_id, ID, required: true
      argument :entitlement, Types::Entitlement::ContractEntitlementInput, required: true

      type Types::Entitlement::ContractEntitlementObject

      def resolve(contract_id:, entitlement:)
        contract = current_organization.contracts.find_by(id: contract_id)
        feature_code = entitlement[:feature_code]
        privilege_codes = entitlement[:privileges].to_a.map(&:privilege_code)

        # A map keeps one value per privilege, so a repeated code is refused, as the REST v2 features endpoint does.
        repeated_index = privilege_codes.each_index.find { privilege_codes.index(privilege_codes[it]) != it }
        if repeated_index
          return validation_error(
            messages: {BaseService::ValidationFailure.item_field(:privileges, repeated_index, :privilege_code) => ["value_already_exist"]}
          )
        end

        privilege_params = entitlement[:privileges]&.map { [it.privilege_code, it.value] }.to_h

        result = ::Entitlement::ContractEntitlementUpdateService.call(
          contract:,
          entitlements_params: {feature_code => privilege_params},
          partial: false,
          require_applied_features: true
        )

        result.success? ? result.entitlements.find { it.code == feature_code } : result_error(result)
      end
    end
  end
end
