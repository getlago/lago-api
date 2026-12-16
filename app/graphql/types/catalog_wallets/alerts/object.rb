# frozen_string_literal: true

module Types
  module CatalogWallets
    module Alerts
      class Object < Types::BaseObject
        graphql_name "WalletAlert"
        description "An alert on the balance of a wallet, triggered when it falls under one of its thresholds"

        field :id, ID, null: false
        field :wallet_id, ID, null: false, method: :plan_wallet_id

        field :alert_type, Types::CatalogWallets::Alerts::AlertTypeEnum, null: false
        field :code, String, null: false
        field :direction, Types::UsageMonitoring::Alerts::DirectionEnum, null: false
        field :name, String, null: true

        field :thresholds, [Types::UsageMonitoring::Alerts::ThresholdObject], null: false

        field :created_at, GraphQL::Types::ISO8601DateTime, null: false
        field :updated_at, GraphQL::Types::ISO8601DateTime, null: false

        # Wallet alerts have no direction column: both of their metrics watch a balance going down.
        def direction
          object.decreasing? ? "decreasing" : "increasing"
        end

        # Same order as the REST serializer: one-time thresholds by value, then the recurring one
        def thresholds
          dataloader.with(Sources::ActiveRecordAssociation, :thresholds).load(object).sort_by { [it.recurring ? 1 : 0, it.value] }
        end
      end
    end
  end
end
