# frozen_string_literal: true

module OrganizationDeletionRequests
  class NotifyJob < ApplicationJob
    queue_as :default

    retry_on OrganizationDeletionRequests::NotifyService::DeliveryError, wait: :polynomially_longer, attempts: 5

    def perform(deletion_request_id, event, organization_id = nil, error_class = nil)
      deletion_request = OrganizationDeletionRequest.find(deletion_request_id)
      OrganizationDeletionRequests::NotifyService.call!(deletion_request:, event:, organization_id:, error_class:)
    end
  end
end
