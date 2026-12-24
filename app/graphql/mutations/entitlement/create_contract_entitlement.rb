# frozen_string_literal: true

module Mutations
  module Entitlement
    class CreateContractEntitlement < BaseMutation
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:update"

      graphql_name "CreateContractEntitlement"
      description "Grants a feature to a contract: a feature its plan lacks, or a plan feature removed from it"

      argument :contract_id, ID, required: true
      argument :entitlement, Types::Entitlement::ContractEntitlementInput, required: true

      type Types::Entitlement::ContractEntitlementObject

      def resolve(contract_id:, entitlement:)
        contract = current_organization.contracts.find_by(id: contract_id)

        result = ::Entitlement::ContractEntitlementGrantService.call(
          contract:,
          feature_code: entitlement[:feature_code],
          values: entitlement[:privileges]&.map { {privilege_code: it.privilege_code, value: it.value} }
        )

        if result.success?
          result.entitlement
        elsif result.error.is_a?(BaseService::ValidationFailure)
          validation_error(messages: privilege_error(result).codes)
        else
          result_error(result)
        end
      end

      private

      # The grant service names the fields of the REST request, where a value error names its item (values[n].value),
      # and this input names the list privileges.
      def privilege_error(result)
        result.error.remap(result) { it.to_s.sub(/\Avalues(?=\[|\z)/, "privileges").to_sym }
      end
    end
  end
end
