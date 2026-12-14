# frozen_string_literal: true

module OrganizationDeletionRequests
  # Removes what Lago keeps outside its database for organizations about to be purged, while the credentials to reach
  # it still exist: the webhook endpoints registered in their Stripe accounts, connections kept or deleted, and the
  # Nango connections of their integrations. The copies held in the customer's own tools are theirs to delete.
  # Each step is idempotent, so a purge run that failed or stopped calls it again.
  class DisconnectService < BaseService
    Result = BaseResult

    NANGO_INTEGRATION_TYPES = %w[
      Integrations::AnrokIntegration
      Integrations::AvalaraIntegration
      Integrations::HubspotIntegration
      Integrations::NetsuiteIntegration
      Integrations::QuickbooksIntegration
      Integrations::XeroIntegration
    ].freeze

    def initialize(organizations:)
      @organizations = organizations
      super
    end

    def call
      organization_ids = organizations.map(&:id)

      PaymentProviders::StripeProvider.with_discarded.where(organization_id: organization_ids).find_each do
        PaymentProviders::Stripe::UnregisterWebhookService.call!(it)
      end

      Integrations::BaseIntegration.where(organization_id: organization_ids, type: NANGO_INTEGRATION_TYPES).find_each do
        Integrations::Aggregator::DeleteConnectionService.call!(
          integration: it,
          excluded_organization_ids: organization_ids,
          raise_errors: true
        )
      end

      result
    end

    private

    attr_reader :organizations
  end
end
