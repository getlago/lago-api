# frozen_string_literal: true

module Types
  module Entitlement
    class PlanEntitlementObject < Types::BaseObject
      graphql_name "PlanEntitlement"

      field :code, String, null: false
      field :description, String, null: true
      field :name, String, null: false
      field :privileges, [PlanEntitlementPrivilegeObject], null: false

      def code
        object.feature.code
      end

      def name
        object.feature.name
      end

      def description
        object.feature.description
      end

      def privileges
        if object.catalog_plan_id
          object.ordered_kept_values
        else
          # Legacy plan GraphQL keeps its order, by value creation.
          object.values.order(:created_at)
        end
      end
    end
  end
end
