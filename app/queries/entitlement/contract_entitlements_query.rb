# frozen_string_literal: true

module Entitlement
  # The rows that grant the features of a contract: the catalog plan row unless the contract removed its feature,
  # else the contract's own row, newest first as `SubscriptionEntitlementQuery` lists them. A cursor replaces that
  # order with its own. `SubscriptionEntitlementQuery` decides which rows grant, so the rule lives there only.
  class ContractEntitlementsQuery < BaseQuery
    Result = BaseResult[:entitlements]
    Filters = BaseFilters[:contract_id]

    def call
      contract = organization.contracts.find_by(id: filters.contract_id)
      return result.not_found_failure!(resource: "contract") unless contract

      granting_ids = SubscriptionEntitlement.for_contract(contract, without_privileges: true).map(&:granting_entitlement_id)
      # The plan and contract filters let the planner read their indexes instead of every entitlement of the organization.
      entitlements = Entitlement
        .where(catalog_plan_id: contract.catalog_plan_id).or(Entitlement.where(contract_id: contract.id))
        .where(organization:, id: granting_ids)
        .newest_first

      result.entitlements = paginate(entitlements)
      result
    rescue BaseService::FailedResult
      result
    end
  end
end
