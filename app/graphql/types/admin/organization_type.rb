# frozen_string_literal: true

module Types
  module Admin
    class OrganizationType < Types::BaseObject
      graphql_name "AdminOrganization"

      include Types::Organizations::EnvironmentFields

      field :activation_status, Types::Organizations::ActivationStatusEnum, null: false, method: :effective_activation_status
      field :created_at, GraphQL::Types::ISO8601DateTime, null: false
      # Null unless `activation_status` reads deactivated: with self-serve off the stored columns are ignored.
      field :deactivated_at, GraphQL::Types::ISO8601DateTime, null: true
      field :deactivated_by_email, String, null: true, description: "The CS admin who deactivated it"
      field :deactivation_note, String, null: true
      field :deactivation_reason, Types::Admin::DeactivationReasonEnum, null: true
      field :deletion_request, Types::Admin::OrganizationDeletionRequestType, null: true,
        description: "The deletion request of the organization, or of its production for a sandbox"
      field :email, String, null: true
      field :feature_flags, [String], null: false
      field :id, ID, null: false
      field :name, String, null: false
      field :premium_integrations, [String], null: false

      # A sandbox is deleted with its production, under the production's request.
      def deletion_request
        if object.sandbox?
          production = linked_organization(:production_organization)
          production && dataloader.with(Sources::ActiveRecordAssociation, :deletion_request).load(production)
        else
          dataloader.with(Sources::ActiveRecordAssociation, :deletion_request).load(object)
        end
      end

      def feature_flags
        object.feature_flags.select { |flag| FeatureFlag.valid?(flag) }
      end

      def deactivated_at
        object.deactivated_at if object.deactivated?
      end

      def deactivation_note
        object.deactivation_note if object.deactivated?
      end

      def deactivation_reason
        object.deactivation_reason if object.deactivated?
      end

      def deactivated_by_email
        if object.deactivated? && object.deactivated_by_user_id
          dataloader.with(Sources::ActiveRecordAssociation, :deactivated_by_user).load(object)&.email
        end
      end

      private

      # Admin-only type: the pair is shown without the membership gate of the user-facing types.
      def linked_organization(association)
        dataloader.with(Sources::ActiveRecordAssociation, association).load(object)
      end
    end
  end
end
