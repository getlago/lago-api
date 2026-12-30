# frozen_string_literal: true

module Resolvers
  module Entitlement
    class ContractEntitlementsResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "contracts:view"

      description "Query the effective entitlements of a contract"

      argument :contract_id, ID, required: true
      argument :limit, Integer, required: false
      argument :page, Integer, required: false

      type Types::Entitlement::ContractEntitlementObject.collection_type, null: false

      # Pages on the plan or contract row that grants each feature, then resolves the effective entitlement of the
      # features of the page.
      def resolve(contract_id:, page: nil, limit: nil)
        return validation_error(messages: {limit: ["value_is_out_of_range"]}) if limit && !limit.positive?

        contract = current_organization.contracts.find(contract_id)

        result = ::Entitlement::ContractEntitlementsQuery.call(
          organization: current_organization,
          pagination: {page:, limit:},
          filters: {contract_id: contract.id}
        )
        return result_error(result) unless result.success?

        rows = result.entitlements
        Kaminari.paginate_array(
          ::Entitlement::SubscriptionEntitlement.for_contract_entitlements(contract, rows.to_a),
          limit: rows.limit_value,
          offset: rows.offset_value,
          total_count: rows.total_count
        )
      rescue ActiveRecord::RecordNotFound
        not_found_error(resource: "contract")
      end
    end
  end
end
