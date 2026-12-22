# frozen_string_literal: true

module Types
  module Integrations
    class Object < Types::BaseUnion
      graphql_name "Integration"

      possible_types Types::Integrations::Netsuite,
        Types::Integrations::Okta,
        Types::Integrations::EntraId,
        Types::Integrations::Anrok,
        Types::Integrations::Avalara,
        Types::Integrations::Fonoa,
        Types::Integrations::Xero,
        Types::Integrations::Quickbooks,
        Types::Integrations::Hubspot,
        Types::Integrations::Salesforce,
        Types::Integrations::AgentStorefront

      def self.resolve_type(object, _context)
        case object.class.to_s
        when "Integrations::NetsuiteIntegration"
          Types::Integrations::Netsuite
        when "Integrations::OktaIntegration"
          Types::Integrations::Okta
        when "Integrations::EntraIdIntegration"
          Types::Integrations::EntraId
        when "Integrations::AnrokIntegration"
          Types::Integrations::Anrok
        when "Integrations::AvalaraIntegration"
          Types::Integrations::Avalara
        when "Integrations::FonoaIntegration"
          Types::Integrations::Fonoa
        when "Integrations::XeroIntegration"
          Types::Integrations::Xero
        when "Integrations::QuickbooksIntegration"
          Types::Integrations::Quickbooks
        when "Integrations::HubspotIntegration"
          Types::Integrations::Hubspot
        when "Integrations::SalesforceIntegration"
          Types::Integrations::Salesforce
        when "Integrations::AgentStorefrontIntegration"
          Types::Integrations::AgentStorefront
        else
          raise "Unexpected integration type: #{object.inspect}"
        end
      end
    end
  end
end
