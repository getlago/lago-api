# frozen_string_literal: true

module Types
  module CustomerPortal
    module Organizations
      class Object < Types::Organizations::BaseOrganizationType
        graphql_name "CustomerPortalOrganization"
        description "CustomerPortalOrganization"

        field :id, ID, null: false

        field :billing_configuration, Types::Organizations::BillingConfiguration, null: true
        field :customer_portal_locked_fields, [Types::Organizations::CustomerPortalFieldEnum], null: false
        field :default_currency, Types::CurrencyEnum, null: false
        field :logo_url, String
        field :name, String, null: false
        field :premium_integrations, [Types::Integrations::PremiumIntegrationTypeEnum], null: false
        field :sandbox, GraphQL::Types::Boolean, null: false, description: "Whether the organization is a sandbox, whose portal shows test data only"
        field :timezone, Types::TimezoneEnum, null: true

        def logo_url
          context[:customer_portal_user].billing_entity.logo_url || object.logo_url
        end

        # With self-serve off, every organization answers as a production one, as on the app's organization types.
        def sandbox
          Lago::SelfServe.enabled? && object.sandbox?
        end
      end
    end
  end
end
