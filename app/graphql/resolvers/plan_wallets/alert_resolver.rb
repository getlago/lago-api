# frozen_string_literal: true

module Resolvers
  module PlanWallets
    class AlertResolver < Resolvers::BaseResolver
      include RequiresProductCatalog
      include RequiresCatalogWallets
      include AuthenticableApiUser
      include RequiredOrganization

      REQUIRED_PERMISSION = "plans:view"

      description "Query a single alert of a wallet template of a catalog plan"

      argument :id, ID, required: true, description: "Unique ID of the alert"

      type Types::CatalogWallets::Alerts::Object, null: true

      def resolve(id:)
        ::UsageMonitoring::PlanWalletAlert.where(organization: current_organization).find_by(id:) || not_found_error(resource: "alert")
      end
    end
  end
end
