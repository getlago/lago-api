# frozen_string_literal: true

module Scenarios
  # The error of a step, for its `error` option: `status`, `code` and `details`, whatever the interface.
  module Errors
    KEYS = %w[status code details].freeze

    # A REST error: the HTTP status, the `code` of the body, and `error_details` (v1) or `details` (v2).
    REST = lambda { |response, body|
      body = {} unless body.is_a?(Hash)
      {"status" => response.status, "code" => body["code"], "details" => body["error_details"] || body["details"]}
    }

    # A GraphQL error: the extensions of the first error.
    GRAPHQL = ->(errors) { (errors&.first&.fetch("extensions", {}) || {}).slice(*KEYS) }

    # The expected error of a step: each key is optional, and the details are compared exactly.
    EXPECTED = lambda { |error, at|
      at.call("`error` takes #{KEYS.join(", ")}") unless error.is_a?(Hash) && error.any? && (error.keys - KEYS).empty?
      error.key?("details") ? error.merge("details" => {"~exact" => error["details"]}) : error
    }
  end
end
