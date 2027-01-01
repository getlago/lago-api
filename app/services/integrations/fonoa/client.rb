# frozen_string_literal: true

require "lago_http_client"

module Integrations
  module Fonoa
    # Calls the Fonoa tax API directly, without Nango. Soft errors are returned as third party failures,
    # read by the tax services as `error.error_code` and `error.error_message`; throttling and transient errors are raised.
    # A 400 keeps Fonoa's message, which names the missing or invalid field: it is the only hint a user gets
    # to fix the customer or the invoice, and it stays in the organization's own invoice error details.
    class Client
      Result = BaseResult[:calculation]

      PROVIDER_NAME = "fonoa"
      CALCULATIONS_PATH = "/tax/v2/calculations"
      # Sentry tag values: the path without the calculation id, so that the tag stays a short list.
      CALCULATE_ENDPOINT = "POST #{CALCULATIONS_PATH}"
      COMMIT_ENDPOINT = "POST #{CALCULATIONS_PATH}/{id}/commit"
      GET_CALCULATION_ENDPOINT = "GET #{CALCULATIONS_PATH}/{id}"
      OPEN_TIMEOUT = 5
      READ_TIMEOUT = 30
      TIMESTAMP_FORMAT = "%Y-%m-%dT%H:%M:%S%:z"
      CONNECTION_ERRORS = [
        *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES,
        *LagoHttpClient::Client::CONNECT_FALLBACK_ERRORS,
        Net::WriteTimeout,
        Errno::EPIPE
      ].uniq.freeze

      THIRD_PARTY = "Fonoa"

      # Matches the failure message of a 400, `validation: field: message; field: message`. An error without field
      # starts with its code: `validation: 001: Error: customer_zip_code: message`. The last two texts do not name the
      # customer, but Fonoa words the refusal of a supplier address or of a tax category code in another way.
      CUSTOMER_ADDRESS_REFUSED = /
        (?:\Avalidation:[ ]|;[ ])(?:\d+:[ ])?(?:Error:[ ])?
        (?:
          customer[._](?:country|tax_region|zip_code): |
          [Ii]nvalid[ ]zip[ ]code |
          ServiceTypeForCategoryLookup:[ ]No[ ]tax[ ]rates[ ]spec[ ]found
        )
      /x

      # BigDecimal#to_json writes a string, and Fonoa expects a number: the fragment writes the exact decimal as one.
      def self.unit_price(amount_cents, currency)
        amount = BigDecimal(amount_cents.to_s) / Money::Currency.new(currency).subunit_to_unit
        JSON::Fragment.new(amount.to_s("F"))
      end

      def initialize(integration:)
        @integration = integration
      end

      def calculate(payload)
        request(:post, CALCULATIONS_PATH, endpoint: CALCULATE_ENDPOINT, body: payload)
      end

      # Fonoa answers 202 and applies the commit later: the caller reads the calculation back.
      def commit(calculation_id, timestamp:)
        request(
          :post,
          "#{calculation_path(calculation_id)}/commit",
          endpoint: COMMIT_ENDPOINT,
          body: {timestamp: timestamp.strftime(TIMESTAMP_FORMAT)},
          calculation_lookup: true,
          accepted_without_body: true
        )
      end

      def get_calculation(calculation_id)
        request(:get, calculation_path(calculation_id), endpoint: GET_CALCULATION_ENDPOINT, calculation_lookup: true)
      end

      private

      attr_reader :integration

      def request(method, path, endpoint:, body: nil, calculation_lookup: false, accepted_without_body: false)
        result = Result.new
        # Never the API key or the body: the body holds customer data.
        Sentry.set_tags(fonoa_endpoint: endpoint, integration_id: integration.id)
        throttle!

        response = send_request(method, path, body)
        return result if accepted_without_body && response.code.to_i == 202
        return unexpected_body(result, response.code) if response.body.blank?

        calculation = parse(response.body)
        return unexpected_body(result, response.code) unless calculation.is_a?(Hash)

        result.calculation = calculation
        result
      rescue LagoHttpClient::HttpError => e
        handle_error(result, status: e.error_code.to_i, body: e.error_body, method:, path:, calculation_lookup:)
      rescue JSON::ParserError
        unexpected_body(result, response.code)
      rescue *CONNECTION_ERRORS => e
        raise TransientError, "Fonoa did not answer #{method.upcase} #{path}: #{e.class.name}", cause: nil
      end

      # Fonoa counts calls per API key, with a lower limit on the demo host. Over the cap, the call is not sent
      # and the jobs retry it later.
      def throttle!
        limits = (integration.base_url == Integrations::FonoaIntegration::BASE_URLS.fetch("test")) ? :fonoa_test : :fonoa
        return if Throttling.for(limits).check(:client, Digest::SHA2.hexdigest(integration.api_key))

        raise BaseService::ThrottlingError.new(provider_name: PROVIDER_NAME)
      end

      def send_request(method, path, body)
        http_client = LagoHttpClient::Client.new(
          "#{integration.base_url}#{path}",
          open_timeout: OPEN_TIMEOUT,
          read_timeout: READ_TIMEOUT,
          retries_on: [OpenSSL::SSL::SSLError]
        )

        if method == :get
          http_client.get(headers:, json: false)
        else
          http_client.post_with_response(body, headers)
        end
      end

      def headers
        {"Content-Type" => "application/json", "Ocp-Apim-Subscription-Key" => integration.api_key}
      end

      def handle_error(result, status:, body:, method:, path:, calculation_lookup:)
        case status
        when 400
          failure(result, "validation", message: validation_message(body))
        when 401, 403
          failure(result, "invalid_api_key", message: "Fonoa refused the API key")
        when 404
          if calculation_lookup
            failure(result, "calculation_not_found", message: "Fonoa has no calculation with this id")
          else
            unexpected_status(result, status)
          end
        when 420, 429
          # cause: nil keeps the HttpError, whose message holds the response body, out of error trackers.
          raise BaseService::ThrottlingError.new(provider_name: PROVIDER_NAME), cause: nil
        when 408, 409, 423, 500..599
          raise TransientError.new("Fonoa answered HTTP #{status} on #{method.upcase} #{path}", http_status: status), cause: nil
        else
          unexpected_status(result, status)
        end
      end

      def validation_message(body)
        parsed = parse(body)
        messages = Array(parsed["errors"]).grep(Hash).map { |error| field_message(error) }.compact_blank if parsed.is_a?(Hash)

        if messages.present?
          messages.join("; ")
        elsif parsed.is_a?(Hash) && parsed["message"].present?
          parsed["message"].to_s
        else
          "Fonoa answered HTTP 400"
        end
      rescue JSON::ParserError
        "Fonoa answered HTTP 400"
      end

      def field_message(error)
        field = error["field"].presence || error["code"].presence
        [field, error["message"]].compact_blank.join(": ")
      end

      def failure(result, code, message:)
        result.third_party_failure!(third_party: THIRD_PARTY, error_code: code, error_message: message)
      end

      def unexpected_status(result, status)
        failure(result, "unexpected_error", message: "Fonoa answered HTTP #{status}")
      end

      def unexpected_body(result, status)
        failure(result, "unexpected_error", message: "Fonoa answered HTTP #{status} with a body that is not a JSON object")
      end

      def parse(body)
        JSON.parse(body.presence || "{}", decimal_class: BigDecimal)
      end

      def calculation_path(calculation_id)
        raise ArgumentError, "calculation_id is blank" if calculation_id.blank?

        "#{CALCULATIONS_PATH}/#{ERB::Util.url_encode(calculation_id)}"
      end
    end
  end
end
