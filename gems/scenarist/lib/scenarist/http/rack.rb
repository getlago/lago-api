# frozen_string_literal: true

require "rack/mock"

module Scenarist
  class Http
    # Sends the requests to a Rack application, in the process.
    class Rack
      def initialize(app)
        @app = app
      end

      def call(_context, request)
        env = request.headers.to_h do |name, value|
          key = name.upcase.tr("-", "_")
          [%w[CONTENT_TYPE CONTENT_LENGTH].include?(key) ? key : "HTTP_#{key}", value]
        end
        response = ::Rack::MockRequest.new(@app).request(request.verb.upcase, request.path, env.merge(input: request.body.to_s))
        Response.new(status: response.status, headers: response.headers.to_h, body: response.body)
      end
    end
  end
end
