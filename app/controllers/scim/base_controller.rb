# frozen_string_literal: true

module Scim
  # Entry point of the SCIM API under /scim/v2. Every answer, errors included, uses the RFC 7644 envelope. The
  # organization comes only from the token, never from headers, path or params. The token is never logged.
  class BaseController < ApplicationController
    before_action :authenticate
    before_action :throttle_token
    before_action :authorize_organization
    before_action :track_usage

    # Every allowed path without a SCIM resource route lands here, and so do the RecordNotFound and RoutingError that
    # ApplicationController rescues with this method, so the Lago envelope is never rendered under /scim/v2.
    def not_found
      render_scim_error(status: 404, detail: "Resource not found")
    end

    private

    attr_reader :scim_token

    def current_organization
      scim_token&.organization
    end

    # RFC 6750 allows one or more spaces after the scheme.
    def bearer_token
      request.authorization.to_s[/\ABearer +(.+)\z/i, 1]
    end

    # A token with the right secret always authenticates, whatever the failure counters say. Failures are counted per
    # (network, token id) for a known token id, so a dead token behind an identity provider IP shared by many tenants
    # only blocks itself. A malformed or missing token, or an unknown id, is counted and refused per network, before
    # any further work. Each answer for a well-formed token costs one primary key lookup.
    def authenticate
      token_id, secret = ScimToken.parse(bearer_token)
      return fail_authentication(:scim_failed_auth_per_ip, request.remote_ip) unless token_id

      candidate = ScimToken.find_by(id: token_id)
      return fail_authentication(:scim_failed_auth_per_ip, request.remote_ip) unless candidate

      if candidate.authentic?(secret)
        @scim_token = candidate
      else
        fail_authentication(:scim_failed_auth_per_token, request.remote_ip, token_id)
      end
    end

    # 429 when the counter is already at its limit, otherwise the failure is counted and answered 401.
    def fail_authentication(rule, *identifiers)
      return render_too_many_requests(rule, *identifiers) if ::Auth::AttemptsThrottle.at_limit?(rule, *identifiers)

      ::Auth::AttemptsThrottle.hit!(rule, *identifiers)
      response.set_header("WWW-Authenticate", "Bearer")
      render_scim_error(status: 401, detail: "Unauthorized")
    end

    def throttle_token
      if ::Auth::AttemptsThrottle.hit!(:scim_requests_per_token, scim_token.id)
        render_too_many_requests(:scim_requests_per_token, scim_token.id)
      end
    end

    def authorize_organization
      if !current_organization.scim_enabled? || current_organization.awaiting_payment_method?
        render_scim_error(status: 403, detail: "Forbidden")
      end
    end

    # Last, so a request answered 429 or 403 does not count as a use of the token.
    def track_usage
      ScimTokens::TrackUsageService.call(scim_token:)
    end

    def render_too_many_requests(rule, *identifiers)
      response.set_header("Retry-After", ::Auth::AttemptsThrottle.retry_after(rule, *identifiers).to_s)
      render_scim_error(status: 429, detail: "Too many requests")
    end

    def render_scim_error(status:, detail:)
      render(json: Scim::ErrorSerializer.new(status:, detail:).serialize, status:, content_type: "application/scim+json")
    end
  end
end
