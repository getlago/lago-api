# frozen_string_literal: true

module IntegrationCollectionMappings
  class Factory
    def self.new_instance(integration:)
      service_class(integration)
    end

    def self.service_class(integration)
      case integration&.type&.to_s
      when "Integrations::NetsuiteIntegration"
        IntegrationCollectionMappings::NetsuiteCollectionMapping
      when "Integrations::AnrokIntegration"
        IntegrationCollectionMappings::AnrokCollectionMapping
      when "Integrations::AvalaraIntegration"
        IntegrationCollectionMappings::AvalaraCollectionMapping
      when "Integrations::XeroIntegration"
        IntegrationCollectionMappings::XeroCollectionMapping
      when "Integrations::QuickbooksIntegration"
        IntegrationCollectionMappings::QuickbooksCollectionMapping
      when "Integrations::FonoaIntegration"
        IntegrationCollectionMappings::FonoaCollectionMapping
      when "Integrations::StripeInvoicingIntegration"
        IntegrationCollectionMappings::StripeCollectionMapping
      else
        raise(NotImplementedError)
      end
    end
  end
end
