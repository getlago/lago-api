# frozen_string_literal: true

module Types
  module IntegrationCustomers
    class Fonoa < Types::BaseObject
      graphql_name "FonoaCustomer"

      field :category, Types::IntegrationCustomers::ConnectionCategoryEnum, null: true
      field :code, String, null: true
      field :external_customer_id, String, null: true
      field :id, ID, null: false
      field :integration_code, String, null: true
      field :integration_id, ID, null: true
      field :integration_type, Types::Integrations::IntegrationTypeEnum, null: true
      field :is_default, Boolean, null: false
      field :sync_with_provider, Boolean, null: true

      def integration_type
        "fonoa"
      end

      def integration_code
        object.integration&.code
      end

      # Fonoa has no customer record, so a Fonoa link never syncs with Fonoa.
      def sync_with_provider
        false
      end
    end
  end
end
