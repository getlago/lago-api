# frozen_string_literal: true

module Auth
  # Shared by the Okta and Entra ID services and SsoProviderKeys, which define `sso_integration`.
  module SsoProviderRequests
    # Counted in production: keep it the same for every provider and endpoint.
    PROVIDER_REQUEST_FAILED_EVENT = "sso_provider_request_failed"
    # For the token and userinfo responses.
    MAX_RESPONSE_BYTES = 1.megabyte
    PROVIDER_ERROR_CODE_FORMAT = /\A[A-Za-z0-9_.-]{1,64}\z/
    PROVIDER_CONNECTION_ERRORS = [
      *LagoHttpClient::Client::TRANSIENT_ERROR_CLASSES,
      IOError, SystemCallError, Timeout::Error,
      Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError, Zlib::Error
    ].freeze

    private

    # Returns the parsed response of the block, or nil once its failure is logged. The caller handles the nil: one that
    # raises its own error does so outside the rescue, so that error has no `cause` holding the response body.
    def sso_provider_request(endpoint)
      response = yield
      if response.is_a?(Hash)
        response
      else
        raise JSON::ParserError
      end
    rescue LagoHttpClient::HttpError => e
      log_provider_request_failure(endpoint, status: e.error_code, provider_error_code: provider_error_code(e.error_body))
    rescue LagoHttpClient::BlockedAddressError, LagoHttpClient::ResponseTooLargeError, JSON::ParserError,
      *PROVIDER_CONNECTION_ERRORS => e
      log_provider_request_failure(endpoint, error_class: e.class.name)
    end

    # One JSON object per line, so log queries can filter on its keys.
    # Never the error message or the response body: they can hold tokens and the email of the user.
    def log_provider_request_failure(endpoint, status: nil, provider_error_code: nil, error_class: nil)
      Rails.logger.warn({
        message: "The request to the SSO provider failed",
        event: PROVIDER_REQUEST_FAILED_EVENT,
        integration_id: sso_integration.id,
        organization_id: sso_integration.organization_id,
        endpoint:,
        status:,
        provider_error_code:,
        error_class:
      }.to_json)
      nil
    end

    # `error` for OAuth, `error.code` for Microsoft Graph, `errorCode` for Okta. The format keeps out
    # emails and long values. It does not guarantee that a short opaque value is never logged.
    def provider_error_code(body)
      data = JSON.parse(body.to_s)
      return unless data.is_a?(Hash)

      code = case data["error"]
      when String then data["error"]
      when Hash then data["error"]["code"]
      else data["errorCode"]
      end

      code if code.is_a?(String) && code.valid_encoding? && code.match?(PROVIDER_ERROR_CODE_FORMAT)
    rescue JSON::ParserError, EncodingError
      nil
    end
  end
end
