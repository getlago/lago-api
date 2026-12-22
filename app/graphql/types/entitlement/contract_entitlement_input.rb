# frozen_string_literal: true

module Types
  module Entitlement
    class ContractEntitlementInput < Types::BaseInputObject
      graphql_name "ContractEntitlementInput"

      description "Input for setting a contract entitlement"

      argument :feature_code, String, required: true
      argument :privileges, [ContractEntitlementPrivilegeInput], required: false, description: "The privileges configuration"
    end
  end
end
