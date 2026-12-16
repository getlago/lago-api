# frozen_string_literal: true

module Types
  module PlanWallets
    class Object < Types::BaseObject
      graphql_name "PlanWallet"
      description "A wallet template of a catalog plan, copied to the contracts of the plan"

      field :id, ID, null: false

      include Types::CatalogWallets::SettingsFields
    end
  end
end
