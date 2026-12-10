# frozen_string_literal: true

module Scim
  # Entry point of the SCIM API under /scim/v2. Every answer, errors included, uses the RFC 7644 envelope. The
  # organization comes only from the token, never from headers, path or params. The token is never logged.
  class BaseController < ApplicationController
    before_action :refuse_throttled_client
    before_action :authenticate
    before_action :track_usage
    before_action :throttle_token
    before_action :authorize_organization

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

    def bearer_token
      request.authorization.to_s[/\ABearer (.+)\z/i, 1]
    end

    # The token id parsed from a well-formed bearer value, before any query; nil for a malformed or missing token.
    def bearer_token_id
      ScimToken::TOKEN_FORMAT.match(bearer_token.to_s)&.[](1)
    end

    # The failed-auth counter of this request: (network, token id) for a well-formed token, so a dead token behind a
    # shared identity provider IP blocks only itself; the network alone for a malformed or missing token.
    def failed_auth_counter
      @failed_auth_counter ||= if bearer_token_id
        [:scim_failed_auth_per_token, request.remote_ip, bearer_token_id]
      else
        [:scim_failed_auth_per_ip, request.remote_ip]
      end
    end

    # Answers before any token lookup, so a client guessing tokens cannot reach the database.
    def refuse_throttled_client
      if ::Auth::AttemptsThrottle.at_limit?(*failed_auth_counter)
        render_too_many_requests(*failed_auth_counter)
      end
    end

    def authenticate
      @scim_token = ScimToken.authenticate(bearer_token)
      return if scim_token

      ::Auth::AttemptsThrottle.hit!(*failed_auth_counter)
      response.set_header("WWW-Authenticate", "Bearer")
      render_scim_error(status: 401, detail: "Unauthorized")
    end

    def track_usage
      ScimTokens::TrackUsageService.call(scim_token:)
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

    def render_too_many_requests(rule, *identifiers)
      response.set_header("Retry-After", ::Auth::AttemptsThrottle.retry_after(rule, *identifiers).to_s)
      render_scim_error(status: 429, detail: "Too many requests")
    end

    def render_scim_error(status:, detail:)
      render(json: Scim::ErrorSerializer.new(status:, detail:).serialize, status:, content_type: "application/scim+json")
    end
  end
end
