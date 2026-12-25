# frozen_string_literal: true

require "net/http"
require "uri"

module Scenarist
  class Http
    # Sends the requests to a running server.
    class NetHttp
      def initialize(base_url)
        @base_url = base_url
      end

      def call(_context, request)
        uri = URI.join(@base_url, request.path)
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https") do |http|
          http.send_request(request.verb.upcase, uri.request_uri, request.body, request.headers)
        end
        Response.new(status: response.code.to_i, headers: response.to_hash.transform_values(&:first), body: response.body.to_s)
      end
    end
  end
end
