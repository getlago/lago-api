# frozen_string_literal: true

module Types
  module Entitlement
    class ContractEntitlementSourceEnum < Types::BaseEnum
      graphql_name "ContractEntitlementSourceEnum"

      value "plan"
      value "contract"
    end
  end
end
