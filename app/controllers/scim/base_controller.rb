# frozen_string_literal: true

module Scim
  # Entry point of the SCIM API under /scim/v2. Every answer, errors included, uses the RFC 7644 envelope. The
  # organization comes only from the token, never from headers, path or params. The token is never logged.
  class BaseController < ApplicationController
    include Scim::RequestParsing
    include Scim::RequestScrubbing

    # Rails picks the handler declared last, so the not-found rescues are redeclared after the catch-all.
    rescue_from StandardError, with: :internal_error
    rescue_from ActionController::RoutingError, ActiveRecord::RecordNotFound, with: :not_found

    # It reads the params, so the body, before authentication. Scim::RequestParsing sets the format instead.
    skip_before_action :set_json_format

    before_action :authenticate
    before_action :throttle_token
    before_action :authorize_organization
    before_action :track_usage
    before_action :parse_body

    # Every allowed path without a SCIM resource route lands here, and so do the RecordNotFound and RoutingError that
    # ApplicationController rescues with this method, so the Lago envelope is never rendered under /scim/v2.
    def not_found
      render_scim_error(status: 404, detail: "Resource not found")
    end

    private

    attr_reader :scim_token

    # The instrumentation of Rails reads the params, the path and the format before any callback.
    def process_action(*)
      scrub_request
      prepare_request
      super
    end

    # Lograge adds custom_payload to the log line. The id comes from the token as sent, so a 401 has it too.
    def append_info_to_payload(payload)
      super
      payload[:custom_payload] = {scim_token_id: ScimToken.parse(bearer_token)&.first}
    end

    def current_organization
      scim_token&.organization
    end

    # RFC 6750 allows one or more spaces after the scheme.
    def bearer_token
      request.authorization.to_s[/\ABearer +(.+)\z/i, 1]
    end

    # The right secret always authenticates, whatever the failure counters say (see AttemptsThrottle::RULES).
    def authenticate
      token_id, secret = ScimToken.parse(bearer_token)
      return fail_authentication(*network_counters) unless token_id

      # Revoked tokens included, so a dead token left in an identity provider is counted on its own id.
      candidate = ScimToken.with_discarded.find_by(id: token_id)
      return fail_authentication(*network_counters) unless candidate

      if candidate.authentic?(secret)
        @scim_token = candidate
      else
        fail_authentication([:scim_failed_auth_per_token, request.remote_ip, token_id])
      end
    end

    # A malformed or missing token, or an unknown id: counted per network and per block of networks.
    def network_counters
      [[:scim_failed_auth_per_ip, request.remote_ip], [:scim_failed_auth_per_ip_block, request.remote_ip]]
    end

    # Each counter is [rule, *identifiers]. Every one is hit; the first that goes over its limit answers the 429.
    def fail_authentication(*counters)
      over_limit = counters.map { |rule, *identifiers| ::Auth::AttemptsThrottle.hit!(rule, *identifiers) }
      refused = counters.zip(over_limit).find { |_counter, over| over }&.first
      if refused
        render_too_many_requests(*refused)
      else
        response.set_header("WWW-Authenticate", "Bearer")
        render_scim_error(status: 401, detail: "Unauthorized")
      end
    end

    def throttle_token
      if ::Auth::AttemptsThrottle.hit!(:scim_requests_per_token, scim_token.id)
        render_too_many_requests(:scim_requests_per_token, scim_token.id)
      end
    end

    def authorize_organization
      if !current_organization.scim_enabled? || current_organization.pending_deletion? ||
          current_organization.awaiting_payment_method?
        render_scim_error(status: 403, detail: "Forbidden")
      end
    end

    # After the refusals, so a request answered 429 or 403 does not count as a use of the token.
    def track_usage
      ScimTokens::TrackUsageService.call(scim_token:)
    end

    def render_too_many_requests(rule, *identifiers)
      response.set_header("Retry-After", ::Auth::AttemptsThrottle.retry_after(rule, *identifiers).to_s)
      render_scim_error(status: 429, detail: "Too many requests")
    end

    def internal_error(error)
      Sentry.capture_exception(error) if ENV["SENTRY_DSN"].present?
      Rails.logger.error(["[SCIM] #{error.class}: #{safe_error_message(error)}", *error.backtrace].join("\n"))
      render_scim_error(status: 500, detail: "Internal server error")
    end

    def render_scim_error(status:, detail:, scim_type: nil)
      body = Scim::ErrorSerializer.new(status:, detail:, scim_type:).serialize
      render_scim(body, status:)
    end

    def render_scim(body, status: :ok)
      render(json: body, status:, content_type: "application/scim+json")
    end
  end
end
