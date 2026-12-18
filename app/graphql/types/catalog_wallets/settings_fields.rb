# frozen_string_literal: true

module Types
  module CatalogWallets
    # The settings a plan wallet template and a contract wallet share (CatalogWalletSettings), rendered as REST does.
    module SettingsFields
      extend ActiveSupport::Concern

      included do
        field :code, String, null: false
        field :invoice_display_name, String, null: true
        field :name, String, null: true

        field :currency, Types::CurrencyEnum, null: false
        field :priority, Integer, null: false
        field :tax_application, Types::CatalogWallets::TaxApplicationEnum, null: false
        field :top_up_max_amount_cents, GraphQL::Types::BigInt, null: true
        field :top_up_min_amount_cents, GraphQL::Types::BigInt, null: true

        field :metadata, [Types::Metadata::Object], null: true
        field :scope, [Types::CatalogWallets::Scope::Object], null: false
        field :taxes, [Types::Taxes::Object], null: false

        field :created_at, GraphQL::Types::ISO8601DateTime, null: false
        field :updated_at, GraphQL::Types::ISO8601DateTime, null: false
      end

      def metadata
        dataloader.with(Sources::ActiveRecordAssociation, :metadata).load(object)&.value
      end

      # The REST entries; the Preloader skips selectors the list resolver already loaded.
      def scope
        ActiveRecord::Associations::Preloader.new(records: [object], associations: ::V2::WalletScope::SELECTORS_PRELOAD).call
        ::V2::WalletScope.entries(object.selectors)
      end

      # Latest linked tax first, as REST. Tax's kept default scope leaves a deleted tax out.
      def taxes
        applied_taxes = dataloader.with(Sources::ActiveRecordAssociation, :applied_taxes).load(object)
        sorted = applied_taxes.sort_by { [it.created_at, it.id] }.reverse

        dataloader.with(Sources::ActiveRecordAssociation, :tax).load_all(sorted).compact
      end
    end
  end
end
