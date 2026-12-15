# frozen_string_literal: true

module Entitlement
  # The rows that grant the features of a contract: the catalog plan row unless the contract removed its feature,
  # else the contract's own row. `SubscriptionEntitlementQuery` decides which rows grant, so the rule lives there only.
  class ContractEntitlementsQuery < BaseQuery
    Result = BaseResult[:entitlements]
    Filters = BaseFilters[:contract_id, :created_at_from, :created_at_to]

    def call
      contract = organization.contracts.find_by(id: filters.contract_id)
      return result.not_found_failure!(resource: "contract") unless contract

      granting_ids = SubscriptionEntitlement.for_contract(contract, without_privileges: true).map(&:granting_entitlement_id)
      entitlements = Entitlement.where(organization:, id: granting_ids)
      entitlements = with_date_range(entitlements, :created_at)

      result.entitlements = paginate(entitlements)
      result
    rescue BaseService::FailedResult
      result
    end
  end
end
