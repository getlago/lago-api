# frozen_string_literal: true

module Integrations
  module Aggregator
    # NOTE: Reads whether QuickBooks applies open credits by itself ("Automatically apply credits") through the
    #       Nango proxy. Proxy errors carry the realm id in their URI, so none of them leaves this service: they
    #       become a failure with a fixed code and message.
    class FetchQuickbooksPreferencesService < Integrations::Aggregator::BaseService
      Result = BaseResult[:auto_apply_credit]

      LOOKUP_FAILURE_LOG = "QuickBooks preferences lookup failed"

      def action_path
        "proxy/v3/company/#{ERB::Util.url_encode(integration.realm_id)}/preferences"
      end

      def call
        return lookup_failed if integration.realm_id.blank?

        throttle!(:quickbooks)

        response = http_client.get(headers:)
        auto_apply_credit = response.dig("Preferences", "SalesFormsPrefs", "AutoApplyCredit") if response.is_a?(Hash)
        return lookup_failed unless [true, false].include?(auto_apply_credit)

        result.auto_apply_credit = auto_apply_credit
        result
      rescue LagoHttpClient::HttpError => e
        log_nango_failure(LOOKUP_FAILURE_LOG, e, status: e.error_code)
        raise throttling_error(:quickbooks) if quickbooks_rate_limited?(e)
        # A server error is left to the job's retry. It is raised again without the URI, which holds the realm id.
        raise LagoHttpClient::HttpError.new(e.error_code, "", nil) if e.error_code.to_i >= 500

        lookup_failed
      rescue *LOOKUP_ERRORS => e
        log_nango_failure(LOOKUP_FAILURE_LOG, e)
        lookup_failed
      end

      private

      def lookup_failed
        result.service_failure!(code: "preferences_lookup_failed", message: "QuickBooks preferences lookup failed")
      end
    end
  end
end
