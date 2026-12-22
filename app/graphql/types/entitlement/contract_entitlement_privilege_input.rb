# frozen_string_literal: true

module Types
  module Entitlement
    class ContractEntitlementPrivilegeInput < Types::BaseInputObject
      graphql_name "ContractEntitlementPrivilegeInput"

      description "Input for a contract entitlement privilege value"

      argument :privilege_code, String, required: true
      argument :value, String, required: false, description: "A null value removes the plan value from the contract"
    end
  end
end
