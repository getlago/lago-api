# frozen_string_literal: true

module Types
  module Integrations
    class Fonoa < Types::BaseObject
      graphql_name "FonoaIntegration"

      field :code, String, null: false
      field :id, ID, null: false
      field :name, String, null: false
    end
  end
end
