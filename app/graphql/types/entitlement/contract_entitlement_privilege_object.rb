# frozen_string_literal: true

module Types
  module Entitlement
    class ContractEntitlementPrivilegeObject < Types::BaseObject
      graphql_name "ContractEntitlementPrivilege"

      field :code, String, null: false
      field :config, Types::Entitlement::PrivilegeConfigObject, null: false
      field :name, String, null: true
      field :value_type, Types::Entitlement::PrivilegeValueTypeEnum, null: false

      field :plan_value, String, null: true
      field :source, Types::Entitlement::ContractEntitlementSourceEnum, null: false
      field :value, String, null: true

      # Same rule as V2::ContractEntitlementSerializer: the contract sets the value when it has its own row.
      def source = object.sub_entitlement_value_id ? "contract" : "plan"
    end
  end
end
