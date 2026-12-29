# frozen_string_literal: true

module Integrations
  module Fonoa
    # Raised when Fonoa may accept the same call later: a timeout, a lock or a server error, so the jobs retry it.
    # Its message holds the status and the path only, never the request body or the API key.
    class TransientError < StandardError; end
  end
end
