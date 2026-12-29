# frozen_string_literal: true

require "lago_http_client"

module Integrations
  module Aggregator
    class BaseService < BaseService
      BASE_URL = "https://api.nango.dev/"
      REQUEST_LIMIT_ERROR_CODE = "SSS_REQUEST_LIMIT_EXCEEDED"
      BAD_GATEWAY_ERROR = "502 Bad Gateway"
      TASK_IN_PROGRESS_PATTERN = /\bTask\b.*\bis in progress\b/
      TASK_EXPIRED_PATTERN = /\bTask\b.*\bexpired\b/
      ORCHESTRATOR_FAILURE_PATTERN = %r{POST https?://nango-orchestrator-svc\.nango/v1/immediate failed}
      # NOTE: Providers whose throttled jobs wait for the next rate limit window instead of backing off
      NEXT_WINDOW_RETRY_PROVIDERS = %i[quickbooks].freeze
      # NOTE: Intuit answers 429 with a ThrottlingFault (Error 3001, "message=ThrottleExceeded")
      QUICKBOOKS_RATE_LIMITED_PATTERN = /ThrottleExceeded|ThrottlingFault/
      QUICKBOOKS_QUERY_ACTION = "query-entities"
      QUICKBOOKS_FAULT_CODE = "Validation error"
      QUICKBOOKS_VALIDATION_FAULT = "ValidationFault"
      QUICKBOOKS_AUTO_APPLY_CREDIT_ON = "quickbooks_auto_apply_credit_on"
      # NOTE: Errors of a Nango read other than an HTTP status: an unparsable body or a connection failure
      LOOKUP_ERRORS = [
        JSON::ParserError,
        *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES,
        *LagoHttpClient::Client::CONNECT_FALLBACK_ERRORS
      ].uniq.freeze
      # NOTE: The same for a Nango write, which can also fail while its body is sent or its response read
      WRITE_ERRORS = [
        *LOOKUP_ERRORS,
        Net::WriteTimeout,
        Errno::EPIPE,
        IOError,
        Net::HTTPBadResponse
      ].uniq.freeze

      # The integrations that authorize through Nango, by Organization::INTEGRATIONS name.
      NANGO_INTEGRATION_TYPES = {
        "anrok" => "Integrations::AnrokIntegration",
        "avalara" => "Integrations::AvalaraIntegration",
        "hubspot" => "Integrations::HubspotIntegration",
        "netsuite" => "Integrations::NetsuiteIntegration",
        "quickbooks" => "Integrations::QuickbooksIntegration",
        "xero" => "Integrations::XeroIntegration"
      }.freeze

      # The Nango provider config key of an integration type. sandbox only applies to QuickBooks.
      def self.provider_config_key(integration_type, sandbox: false)
        case integration_type
        when "Integrations::NetsuiteIntegration"
          "netsuite-tba"
        when "Integrations::XeroIntegration"
          "xero"
        when "Integrations::AnrokIntegration"
          "anrok"
        when "Integrations::AvalaraIntegration"
          Rails.env.production? ? "avalara" : "avalara-sandbox"
        when "Integrations::HubspotIntegration"
          "hubspot"
        when "Integrations::QuickbooksIntegration"
          sandbox ? "quickbooks-sandbox" : "quickbooks"
        end
      end

      def self.nango_secret_key
        ENV["NANGO_SECRET_KEY"]
      end

      def self.retryable_errors
        [
          BadGatewayError, RequestLimitError, OutOfMemoryError,
          TaskInProgressError, TaskExpiredError, OrchestratorFailureError,
          ServerContentionError, TimeoutError, ServerError,
          # Fonoa is called directly, without Nango, and raises its own error when it may accept the call later.
          Integrations::Fonoa::TransientError
        ]
      end

      # The customer.tax_provider_error webhook options. The integration is nil when the customer's
      # tax link was removed.
      def self.tax_error_webhook_options(integration:, code:, message:)
        {
          provider: integration&.provider_key,
          provider_code: integration&.code,
          provider_error: {
            message:,
            error_code: code
          }
        }
      end

      def initialize(integration:, options: {})
        @integration = integration
        @options = options

        super
      end

      # NOTE: Name of the Nango action script triggered through POST /action/trigger
      def action_name
        raise NotImplementedError
      end

      def action_path
        "action/trigger"
      end

      # A QuickBooks integration whose connection now points at another company never reaches Nango.
      def call_with_middlewares(&block)
        with_middlewares { realm_id_mismatch_blocked? ? realm_id_changed_failure : call(&block) }
      end

      private

      attr_reader :integration, :options

      def realm_id_mismatch_blocked?
        integration.is_a?(::Integrations::QuickbooksIntegration) && integration.realm_id_mismatch?
      end

      # Never the connection id, the headers or a body: they can hold OAuth credentials.
      def realm_id_changed_failure
        details = {
          organization_id: integration.organization_id,
          integration_id: integration.id,
          provider_config_key: provider_key
        }

        Rails.logger.warn("QuickBooks call blocked: realm id changed #{details.to_json}")
        result.forbidden_failure!(code: "realm_id_changed")
      end

      # NOTE: Extend it with other providers if needed
      def provider
        case integration.type
        when "Integrations::NetsuiteIntegration"
          "netsuite"
        when "Integrations::XeroIntegration"
          "xero"
        when "Integrations::AnrokIntegration"
          "anrok"
        when "Integrations::AvalaraIntegration"
          "avalara"
        when "Integrations::HubspotIntegration"
          "hubspot"
        when "Integrations::QuickbooksIntegration"
          "quickbooks"
        end
      end

      # The Nango provider config key, which can differ from Integrations::BaseIntegration#provider_key
      # (netsuite-tba for NetSuite, quickbooks-sandbox for a sandbox QuickBooks integration).
      def provider_key
        sandbox = integration.is_a?(::Integrations::QuickbooksIntegration) && integration.sandbox?

        Integrations::Aggregator::BaseService.provider_config_key(integration.type, sandbox:)
      end

      def throttle!(*providers)
        providers.each do |provider_name|
          if provider == provider_name.to_s
            raise throttling_error(provider_name) \
              unless Throttling.for(provider_name.to_sym).check(:client, throttle_key)
          end
        end
      end

      def throttling_error(provider_name)
        if NEXT_WINDOW_RETRY_PROVIDERS.include?(provider_name.to_sym)
          return BaseService::NextWindowThrottlingError.new(provider_name:, retry_after: next_window_in(provider_name))
        end

        BaseService::ThrottlingError.new(provider_name:)
      end

      # The throttling gem counts in fixed buckets (Time.now.to_i / period): the next one opens at the
      # end of the shortest period. Limits are either one flat entry ({limit:, period:}) or named
      # entries ({minutely: {limit:, period:}}). Only the next-window providers reach this, and QuickBooks
      # has a single minutely limit, so the shortest period is the one that refused the call.
      def next_window_in(provider_name)
        limits = Throttling.limits[provider_name.to_sym]
        limits = {limit: limits} if limits.is_a?(Hash) && limits.key?(:period)
        periods = Array(limits&.values).filter_map { |limit| limit[:period].to_i if limit.is_a?(Hash) }.select(&:positive?)
        return BaseService::NextWindowThrottlingError::DEFAULT_RETRY_AFTER if periods.blank?

        period = periods.min
        (period - Time.current.to_i % period).seconds
      end

      def throttle_key
        # Hubspot, Xero and Avalara calls are throttled globally, NetSuite per client id and Anrok per api key.
        # Intuit counts QuickBooks calls per company, so they are throttled per company (realm id) and Nango
        # provider key, which keeps sandbox and production companies apart. Before the realm id is known,
        # the connection id is used. Every per-tenant value is digested.
        case provider
        when "netsuite"
          Digest::SHA2.hexdigest(integration.client_id)
        when "anrok"
          Digest::SHA2.hexdigest(integration.api_key)
        when "quickbooks"
          Digest::SHA2.hexdigest(integration.realm_id.present? ? "#{provider_key}:#{integration.realm_id}" : integration.connection_id)
        else
          provider.to_s
        end
      end

      def http_client
        LagoHttpClient::Client.new(endpoint_url, retries_on: [OpenSSL::SSL::SSLError])
      end

      # For Nango calls made inside a GraphQL request: short timeouts, and max_retries: 0 turns off
      # Net::HTTP's own retry of an idempotent GET after a read timeout.
      def request_http_client
        LagoHttpClient::Client.new(endpoint_url, open_timeout: 5, read_timeout: 10, write_timeout: 10, max_retries: 0)
      end

      def endpoint_url
        "#{BASE_URL}#{action_path}"
      end

      def headers
        {
          "Connection-Id" => integration.connection_id,
          "Authorization" => "Bearer #{secret_key}",
          "Provider-Config-Key" => provider_key
        }
      end

      # Never the response body, the headers, the URI or the connection id: they can hold OAuth credentials
      # or the QuickBooks realm id.
      def log_nango_failure(label, error, status: nil)
        details = {
          organization_id: integration.organization_id,
          provider_config_key: provider_key,
          error: error.class.name,
          status:
        }.compact

        Rails.logger.warn("#{label} #{details.to_json}")
      end

      # NOTE: A service that chains several actions passes the name of each one.
      def trigger_action(input, action_name: self.action_name)
        # NOTE: Every action shares the same URI, so errors are tagged with the action name to tell them apart
        Sentry.set_tags(nango_action: action_name) if defined?(Sentry)

        http_client.post_with_response({action_name:, input:}, headers)
      end

      def deliver_error_webhook(customer:, code:, message:)
        SendWebhookJob.perform_later(
          error_webhook_code,
          customer,
          provider:,
          provider_code: integration.code,
          provider_error: {
            message:,
            error_code: code
          }
        )
      end

      def deliver_integration_error_webhook(integration:, code:, message:)
        SendWebhookJob.perform_later(
          "integration.provider_error",
          integration,
          provider:,
          provider_code: integration.code,
          provider_error: {
            message:,
            error_code: code
          }
        )
      end

      def deliver_tax_error_webhook(customer:, code:, message:)
        SendWebhookJob.perform_later(
          "customer.tax_provider_error",
          customer,
          **self.class.tax_error_webhook_options(integration:, code:, message:)
        )
      end

      def secret_key
        Integrations::Aggregator::BaseService.nango_secret_key
      end

      def error_webhook_code
        case provider
        when "hubspot"
          "customer.crm_provider_error"
        when "avalara"
          "customer.tax_provider_error"
        else
          "customer.accounting_provider_error"
        end
      end

      def code(error)
        json = error.json_message
        safe_dig_str(json, "type") ||
          safe_dig_str(json, "error", "payload", "name") ||
          safe_dig_str(json, "error", "payload", "error", "code") ||
          safe_dig_str(json, "error", "code") ||
          "unexpected_error"
      end

      def message(error)
        json = error.json_message
        safe_dig_str(json, "payload", "message") ||
          safe_dig_str(json, "error", "payload", "message") ||
          safe_dig_str(json, "error", "payload", "error") ||
          safe_dig_str(json, "error", "payload", "error", "message") ||
          safe_dig_str(json, "error", "message") ||
          json.to_json
      end

      # Safe dig method for nested hashes as #dig breaks on non-Hash values
      def safe_dig_str(obj, *keys)
        value = keys.reduce(obj) { |o, k| o.is_a?(Hash) ? o[k].presence : nil }
        value.is_a?(String) ? value : nil
      end

      def request_limit_error?(http_error)
        http_error.error_body.include?(REQUEST_LIMIT_ERROR_CODE)
      end

      # Nango returns an action's upstream 429 inside its own error body, so the body is checked too.
      def quickbooks_rate_limited?(http_error)
        http_error.error_code.to_i == 429 || QUICKBOOKS_RATE_LIMITED_PATTERN.match?(http_error.error_body.to_s)
      end

      # A QuickBooks rate limit waits for the next window instead of failing the job.
      def raise_if_quickbooks_rate_limited!(http_error)
        raise throttling_error(:quickbooks) if provider == "quickbooks" && quickbooks_rate_limited?(http_error)
      end

      # QuickBooks spends every open credit (overpayments, credit memos) on the next invoice created while
      # "Automatically apply credits" is on, so its books would no longer match Lago: nothing is sent until it is
      # turned off. The setting is read at most once every 10 minutes per integration, and a read that is on is
      # also reported once for the whole integration.
      def check_quickbooks_auto_apply_credit!
        auto_apply_credit = Rails.cache.fetch(
          "integrations/quickbooks/#{integration.id}/auto_apply_credit", expires_in: 10.minutes, skip_nil: true
        ) do
          Integrations::Aggregator::FetchQuickbooksPreferencesService.call(integration:).auto_apply_credit.tap do |value|
            if value
              deliver_integration_error_webhook(
                integration:,
                code: QUICKBOOKS_AUTO_APPLY_CREDIT_ON,
                message: "Turn off Automatically apply credits in QuickBooks (Account and settings, Advanced, Automation)"
              )
            end
          end
        end

        code = if auto_apply_credit.nil?
          "quickbooks_preferences_lookup_failed"
        elsif auto_apply_credit
          QUICKBOOKS_AUTO_APPLY_CREDIT_ON
        end
        raise Integrations::Aggregator::BasePayload::Failure.new(nil, code:) if code
      end

      # The QuickBooks Fault ({"Error" => [...], "type" => ...}) that Nango returns inside its error body.
      # The Nango error shape around it is not documented, so the whole parsed body is searched.
      def quickbooks_fault(http_error)
        find_quickbooks_fault(http_error.json_message)
      end

      def find_quickbooks_fault(node)
        case node
        when Hash
          return node["Fault"] if node["Fault"].is_a?(Hash)

          node.each_value.lazy.filter_map { |value| find_quickbooks_fault(value) }.first
        when Array
          node.lazy.filter_map { |value| find_quickbooks_fault(value) }.first
        end
      end

      # QuickBooks query strings are quoted with single quotes, escaped with a backslash.
      def quickbooks_quote(value)
        "'#{value.to_s.gsub(/['\\]/) { |char| "\\#{char}" }}'"
      end

      # Finds a document by its number, or among the customer's documents of its date when it is sent without one.
      def quickbooks_document_filter(body)
        return "DocNumber = #{quickbooks_quote(body["docNumber"])}" if body["docNumber"]

        "CustomerRef = #{quickbooks_quote(body.dig("customerRef", "value"))} AND TxnDate = #{quickbooks_quote(body["txnDate"])}"
      end

      # The records the Nango query-entities action returns for a QuickBooks query, or nil when the body has none.
      def quickbooks_query_records(query)
        body = JSON.parse(trigger_action({query:}, action_name: QUICKBOOKS_QUERY_ACTION).body)
        body["records"] if body.is_a?(Hash) && body["records"].is_a?(Array)
      end

      # create-payment takes no request id, so a payment that a lost response already created is found by its
      # Lago note among the customer's QuickBooks payments of that date.
      def existing_quickbooks_payment_id(input, lookup_failure_code:)
        records = quickbooks_query_records(
          "SELECT Id, PrivateNote FROM Payment WHERE CustomerRef = #{quickbooks_quote(input.dig("CustomerRef", "value"))} " \
          "AND TxnDate = #{quickbooks_quote(input["TxnDate"])}"
        )
        raise Integrations::Aggregator::BasePayload::Failure.new(nil, code: lookup_failure_code) unless records

        records.grep(Hash).find { |record| record["PrivateNote"] == input["PrivateNote"] }&.dig("Id")&.to_s
      end

      # The messages of the QuickBooks ValidationFault that Nango returns when QuickBooks refuses a document,
      # such as a currency the customer does not use. Sending it again cannot succeed, even when the fault
      # carries no message. Nil for every other fault, such as a SystemFault, which is left to the retry.
      def quickbooks_fault_messages(http_error)
        return unless provider == "quickbooks" && http_error.error_code.to_i.between?(400, 499)

        fault = quickbooks_fault(http_error)
        return unless fault&.dig("type") == QUICKBOOKS_VALIDATION_FAULT

        Array(fault["Error"]).filter_map { |error| quickbooks_error_message(error) if error.is_a?(Hash) }
      end

      # "Message: Detail" when the detail adds the reason.
      def quickbooks_error_message(error)
        message = error["Message"].presence
        detail = error["Detail"].presence
        return message || detail unless message && detail && detail != message

        "#{message}: #{detail}"
      end

      def bad_gateway_error?(http_error)
        http_error.error_code.to_s == "502" ||
          http_error.error_body.include?(BAD_GATEWAY_ERROR)
      end

      def task_in_progress_error?(http_error)
        code(http_error) == "action_script_failure" && TASK_IN_PROGRESS_PATTERN.match?(message(http_error))
      end

      def task_expired_error?(http_error)
        code(http_error) == "action_script_failure" && TASK_EXPIRED_PATTERN.match?(message(http_error))
      end

      def orchestrator_failure_error?(http_error)
        code(http_error) == "action_script_failure" && ORCHESTRATOR_FAILURE_PATTERN.match?(message(http_error))
      end

      def parse_response(response)
        JSON.parse(response.body)
      rescue JSON::ParserError
        if response.body.include?(BAD_GATEWAY_ERROR)
          # NOTE: Sometimes, Anrok is responding with an HTTP 200 with a payload containing a 502 error...
          raise(Integrations::Aggregator::BadGatewayError.new(response.body, http_client.uri))
        end

        raise
      end
    end
  end
end
