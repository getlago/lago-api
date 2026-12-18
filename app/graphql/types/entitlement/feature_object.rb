# frozen_string_literal: true

module Types
  module Entitlement
    class FeatureObject < Types::BaseObject
      graphql_name "FeatureObject"

      field :id, ID, null: false

      field :code, String, null: false
      field :description, String, null: true
      field :name, String, null: true

      field :privileges, [Types::Entitlement::PrivilegeObject], null: false

      field :attached_to_plan_or_contract, Boolean, null: false, description: "Whether a plan or a contract entitlement references the feature"
      field :privileges_count, Integer, null: false, description: "Number of privileges attached to a feature"
      field :subscriptions_count, Integer, null: false

      field :created_at, GraphQL::Types::ISO8601DateTime, null: false

      def attached_to_plan_or_contract
        dataloader.with(Sources::CountByForeignKey, ::Entitlement::Entitlement, :entitlement_feature_id, :on_plan_or_contract)
          .load(object.id).positive?
      end

      def privileges_count
        dataloader.with(Sources::CountByForeignKey, ::Entitlement::Privilege, :entitlement_feature_id).load(object.id)
      end
    end
  end
end
