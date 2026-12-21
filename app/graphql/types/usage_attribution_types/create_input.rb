# frozen_string_literal: true

module Types
  module UsageAttributionTypes
    class CreateInput < BaseInputObject
      graphql_name "CreateInput"

      description "Create usage attribution type input arguments"

      argument :attribution_keys, [String], required: true
      argument :code, String, required: true
      argument :description, String, required: false
      argument :name, String, required: false
      argument :parent_id, ID, required: false
      argument :role, Types::UsageAttributionTypes::RoleEnum, required: true
    end
  end
end
