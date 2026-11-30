# frozen_string_literal: true

module Integrations
  module Aggregator
    class SyncService < BaseService
      Result = BaseResult[:response]

      def action_path
        "sync/trigger"
      end

      def call
        payload = {
          provider_config_key: provider_key,
          syncs: sync_list
        }

        response = http_client.post_with_response(payload, headers)
        result.response = response

        result
      end

      private

      # NOTE: Extend it with other providers if needed
      def sync_list
        list = case integration.type
        when "Integrations::NetsuiteIntegration"
          {
            subsidiaries: "netsuite-subsidiaries-sync"
          }
        when "Integrations::XeroIntegration"
          {
            accounts: "xero-accounts-sync",
            items: "xero-items-sync",
            contacts: "xero-contacts-sync"
          }
        when "Integrations::QuickbooksIntegration"
          {
            accounts: "accounts",
            items: "items",
            contacts: "customers",
            tax_codes: "quickbooks-tax-codes"
          }
        end

        return [list[:items]] if options[:only_items]
        return [list[:accounts]] if options[:only_accounts]
        return [list[:contacts]] if options[:only_customers]
        return [list[:tax_codes]] if options[:only_tax_codes]

        # The tax codes sync runs only on demand: a default sync must not depend on it.
        list.except(:tax_codes).values
      end
    end
  end
end
