# frozen_string_literal: true

module Types
  module Entitlement
    class ContractEntitlementObject < Types::BaseObject
      graphql_name "ContractEntitlement"

      field :code, String, null: false
      field :description, String, null: true
      field :name, String, null: false
      field :privileges, [Types::Entitlement::ContractEntitlementPrivilegeObject], null: false
      field :source, Types::Entitlement::ContractEntitlementSourceEnum, null: false

      # Same rule as V2::ContractEntitlementSerializer: a feature the catalog plan grants comes from the plan.
      def source = object.plan_entitlement_id ? "plan" : "contract"
    end
  end
end
