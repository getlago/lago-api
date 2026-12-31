# frozen_string_literal: true

module Scim
  # Rails parses the body before any callback and answers a malformed one outside the SCIM envelope, so SCIM parses it
  # once the token is accepted: call prepare_request before process_action, and parse_body as the last before_action.
  module RequestParsing
    extend ActiveSupport::Concern

    JSON_MEDIA_TYPES = %w[application/scim+json application/json].freeze

    private

    attr_reader :invalid_request

    # Never renders: the refusal waits for parse_body, so an unauthenticated request still gets a counted 401.
    def prepare_request
      # Rails does not parse a body whose parameters are already set.
      request.request_parameters = {}.with_indifferent_access
      check_query_string
      check_media_types
      # Not `request.format=`, which adds a `format` key to the params.
      request.set_header("action_dispatch.request.formats", [Mime[:json]])
    end

    def check_query_string
      request.GET
    rescue ActionController::BadRequest
      @invalid_request = true
      request.set_header("action_dispatch.request.query_parameters", {}.with_indifferent_access)
    end

    def check_media_types
      request.formats
      request.content_mime_type
    rescue ActionDispatch::Http::MimeNegotiation::InvalidType
      @invalid_request = true
      # Rendering reads an invalid Content-Type again, and would raise again.
      request.delete_header("CONTENT_TYPE")
    end

    def parse_body
      return render_scim_error(status: 400, detail: "Invalid request") if invalid_request

      if request.raw_post.present?
        # Ignored, the body would reach the action as an empty one, and a PUT would then clear the resource.
        return render_unsupported_media_type unless JSON_MEDIA_TYPES.include?(request.media_type)

        body = parse_json_object(request.raw_post)
        return render_invalid_syntax unless body

        # Like Rails, it removes the nulls of the arrays, so an action never reads a nil item.
        request.request_parameters = ActionDispatch::ParamBuilder.from_hash(body)
        # Both are memoized without the body. Rails merges the path parameters last, so they win over body keys.
        request.delete_header("action_dispatch.request.parameters")
        self.params = nil
      end

      NullByteGuard.sanitize_params!(request, params)
      # A key cleaned of its null byte may have replaced a path parameter.
      params.merge!(NullByteGuard.sanitize(request, request.path_parameters))
    end

    # The parser message quotes the body, so it is dropped: a body holds personal data.
    def parse_json_object(raw_body)
      text = raw_body.dup.force_encoding(Encoding::UTF_8)
      return unless text.valid_encoding?

      parsed = JSON.parse(text)
      parsed if parsed.is_a?(Hash) && valid_strings?(parsed)
    rescue JSON::ParserError
      nil
    end

    # A lone surrogate escape such as \udc00 is valid JSON text, but parses to a string that is not valid UTF-8.
    def valid_strings?(value)
      case value
      when String then value.valid_encoding?
      when Hash then value.all? { |key, item| valid_strings?(key) && valid_strings?(item) }
      when Array then value.all? { valid_strings?(it) }
      else true
      end
    end

    def render_unsupported_media_type
      render_scim_error(status: 415, detail: "Content-Type must be #{JSON_MEDIA_TYPES.join(" or ")}")
    end

    def render_invalid_syntax
      render_scim_error(status: 400, detail: "Request body must be a valid JSON object", scim_type: "invalidSyntax")
    end
  end
end
