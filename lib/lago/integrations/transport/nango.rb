# frozen_string_literal: true

module Lago
  module Integrations
    module Transport
      # Runs a Nango action for an integration and turns every failure into Lago::Integrations::Errors.
      class Nango
        ENDPOINT = "#{::Integrations::Aggregator::BaseService::BASE_URL}action/trigger".freeze
        REQUEST_LIMIT_ERROR_CODE = ::Integrations::Aggregator::BaseService::REQUEST_LIMIT_ERROR_CODE
        INVALID_LOGIN_ATTEMPT = "INVALID_LOGIN_ATTEMPT"

        def initialize(integration:, definition:)
          @integration = integration
          @definition = definition
        end

        def trigger(action_name, input)
          throttle!
          Sentry.set_tags(nango_action: action_name) if defined?(Sentry)

          response = client.post_with_response({action_name:, input:}, headers)
          JSON.parse(response.body)
        rescue LagoHttpClient::HttpError => e
          raise error_for(e), cause: nil
        end

        private

        attr_reader :integration, :definition

        def options
          definition.transport_options
        end

        def throttle!
          name = options[:throttle]
          return unless name
          return if Throttling.for(name.to_sym).check(:client, name.to_s)

          raise BaseService::ThrottlingError.new(provider_name: name)
        end

        def client
          LagoHttpClient::Client.new(ENDPOINT, retries_on: [OpenSSL::SSL::SSLError])
        end

        def headers
          {
            "Connection-Id" => integration.connection_id,
            "Authorization" => "Bearer #{::Integrations::Aggregator::BaseService.nango_secret_key}",
            "Provider-Config-Key" => options.fetch(:provider_config_key)
          }
        end

        def error_for(http_error)
          attributes = {code: code(http_error), message: message(http_error)}
          return Errors::Throttled.new(**attributes) if http_error.error_body.to_s.include?(REQUEST_LIMIT_ERROR_CODE)
          return Errors::Transient.new(**attributes) if transient?(http_error)

          Errors::Refused.new(**attributes)
        end

        def transient?(http_error)
          status = http_error.error_code.to_i
          (status >= 500 || status == 424) && !http_error.error_body.to_s.include?(INVALID_LOGIN_ATTEMPT)
        end

        def code(http_error)
          json = http_error.json_message
          dig_string(json, "type") ||
            dig_string(json, "error", "payload", "name") ||
            dig_string(json, "error", "payload", "error", "code") ||
            dig_string(json, "error", "code") ||
            "unexpected_error"
        end

        def message(http_error)
          json = http_error.json_message
          dig_string(json, "payload", "message") ||
            dig_string(json, "error", "payload", "message") ||
            dig_string(json, "error", "payload", "error") ||
            dig_string(json, "error", "payload", "error", "message") ||
            dig_string(json, "error", "message") ||
            json.to_json
        end

        def dig_string(object, *keys)
          value = keys.reduce(object) { |o, k| o.is_a?(Hash) ? o[k].presence : nil }
          value.is_a?(String) ? value : nil
        end
      end
    end
  end
end
