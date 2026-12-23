# frozen_string_literal: true

module Integrations
  module Fonoa
    # Raised when Fonoa may accept the same call later: a timeout, a lock or a server error.
    # Its message holds the status and the path only, never the request body or the API key.
    class TransientError < StandardError
      attr_reader :http_status

      def initialize(message, http_status: nil)
        @http_status = http_status

        super(message)
      end
    end
  end
end
