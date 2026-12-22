# frozen_string_literal: true

module Api
  # Abstract: its callbacks and rescues render errors with the renderers of each version, which it
  # does not define. A controller inherits Api::V1::BaseController (Api::V1Errors) or
  # Api::V2::BaseController (Api::V2Errors).
  class BaseController < ApplicationController
    abstract!

    include Pagination
    include Common

    # Prepended, so that it runs before the authentication and authorization callbacks and
    # 401 and 403 responses carry the header too. Keyed on the path rather than set by the
    # v2 controllers: every /api/v2 path is beta by contract, including those still served
    # by v1 controllers.
    prepend_before_action :set_beta_header!, if: :api_v2_request?

    before_action :authenticate
    before_action :refuse_inactive_organization
    before_action :set_context_source
    before_action :track_api_key_usage
    before_action :authorize
    include Trackable
    include ApiLoggable

    # A number too large for its column (bigint amounts, integer terms) fails when it is saved.
    rescue_from ActiveModel::RangeError, ActiveRecord::RangeError, with: :value_out_of_range_error

    before_action :strip_null_bytes

    private

    attr_reader :current_api_key, :current_organization

    def ensure_organization_uses_clickhouse
      forbidden_error(code: "endpoint_not_available") unless current_organization.clickhouse_events_store?
    end

    def authenticate
      return unauthorized_error unless auth_token

      @current_api_key, organization = ApiKeys::CacheService.call(auth_token, with_cache: cached_api_key?)
      return unauthorized_error unless current_api_key

      @current_organization = organization
      true
    end

    # An organization pending deletion, or its sandbox, stays closed until the purge. A self-serve production
    # organization waiting for a payment method opens only once billing-accounts activates it. A production
    # deactivated by CS stays closed until reactivated, and so does its sandbox when the reason locks it.
    # Whatever changes one of these states clears the API key cache, so the cached copy can be trusted.
    # The deactivation reason is never in the response.
    def refuse_inactive_organization
      if current_organization.pending_deletion?
        forbidden_error(code: "organization_pending_deletion")
      elsif current_organization.awaiting_payment_method?
        forbidden_error(code: "organization_inactive")
      elsif current_organization.deactivated? || current_organization.sandbox_locked?
        forbidden_error(code: "organization_deactivated")
      end
    end

    def auth_token
      request.headers["Authorization"]&.split(" ")&.second
    end

    def set_context_source
      CurrentContext.source = "api"
      CurrentContext.api_key_id = current_api_key.id
    end

    def set_beta_header!
      response.set_header("X-Lago-Endpoint-Status", "beta")
    end

    def api_v2_request?
      request.path.start_with?("/api/v2/")
    end

    def track_api_key_usage
      return unless track_api_key_usage?

      Rails.cache.write(
        "api_key_last_used_#{current_api_key.id}",
        Time.current.iso8601
      )
    end

    def track_api_key_usage?
      true
    end

    def strip_null_bytes
      NullByteGuard.sanitize_params!(request, params)
    end

    def value_out_of_range_error
      validation_errors(errors: {base: ["value_is_out_of_range"]})
    end

    def authorize
      return if current_api_key.permit?(resource_name, mode)

      forbidden_error(code: "#{mode}_action_not_allowed_for_#{resource_name}")
    end

    def resource_name
      nil
    end

    def mode
      (request.method == "GET") ? "read" : "write"
    end

    def cached_api_key?
      false
    end
  end
end
