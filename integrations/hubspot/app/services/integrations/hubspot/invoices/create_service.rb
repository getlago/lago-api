# frozen_string_literal: true

module Integrations
  module Hubspot
    module Invoices
      class CreateService < Integrations::Sync::BaseService
        ACTION = "create-record"
        RESOURCE_TYPE = :invoice

        private

        # The custom object must hold the current properties before a record is created.
        def prepare
          Integrations::Hubspot::Invoices::DeployPropertiesService.call(integration:)
        end

        def payload
          Integrations::Aggregator::Invoices::Payloads::Hubspot.new(integration_customer: link, invoice: record).create_body
        end

        def external_id_from(response)
          response["id"]
        end

        def after_sync
          Integrations::Aggregator::Invoices::Hubspot::CreateCustomerAssociationJob.perform_later(invoice: record)
        end
      end
    end
  end
end
