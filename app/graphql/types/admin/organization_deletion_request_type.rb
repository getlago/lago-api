# frozen_string_literal: true

module Types
  module Admin
    class OrganizationDeletionRequestType < Types::BaseObject
      graphql_name "AdminOrganizationDeletionRequest"
      description "The deletion request of an organization, from the CS admin request to the purge"

      field :failed_at, GraphQL::Types::ISO8601DateTime, null: true
      field :id, ID, null: false
      field :last_error, GraphQL::Types::JSON, null: true
      field :purge_at, GraphQL::Types::ISO8601DateTime, null: false
      field :purged_at, GraphQL::Types::ISO8601DateTime, null: true
      field :requested_at, GraphQL::Types::ISO8601DateTime, null: false, method: :created_at
      field :status, Types::Admin::OrganizationDeletionRequestStatusEnum, null: false
    end
  end
end
