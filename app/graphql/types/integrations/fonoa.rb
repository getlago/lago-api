# frozen_string_literal: true

module Types
  module Integrations
    class Fonoa < Types::BaseObject
      graphql_name "FonoaIntegration"

      field :api_key, ObfuscatedStringType, null: false
      field :code, String, null: false
      field :environment, Types::Integrations::Fonoa::EnvironmentEnum, null: false
      field :failed_invoices_count, Integer, null: true
      field :has_mappings_configured, Boolean
      field :id, ID, null: false
      field :lookup_enabled, Boolean, null: false
      field :name, String, null: false

      # Fonoa needs a tax code for every fee, so the fallback item is the mapping that makes invoices pass.
      def has_mappings_configured
        object.integration_collection_mappings
          .where(type: "IntegrationCollectionMappings::FonoaCollectionMapping", mapping_type: :fallback_item)
          .exists?
      end

      def lookup_enabled
        ActiveModel::Type::Boolean.new.cast(object.lookup_enabled) || false
      end

      def failed_invoices_count
        object.organization.failed_tax_invoices_count
      end
    end
  end
end
