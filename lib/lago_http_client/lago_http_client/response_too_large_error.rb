# frozen_string_literal: true

module LagoHttpClient
  class ResponseTooLargeError < StandardError
    def initialize(max_response_bytes)
      super("The response body is over #{max_response_bytes} bytes")
    end
  end
end
