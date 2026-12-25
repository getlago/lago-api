# frozen_string_literal: true

require "json"
require_relative "../http"

module Scenarist
  class GraphQL
    # Posts the queries to a GraphQL endpoint through an HTTP transport (Http::Rack, Http::NetHttp...).
    class HttpEndpoint
      def initialize(transport:, path: "/graphql", authenticate: nil)
        @transport = transport
        @path = path
        @authenticate = authenticate
      end

      def call(context, step, query:, variables:)
        request = Http::Request.new(verb: "post", path: @path, headers: Http::HEADERS.dup, body: {query:, variables:}.to_json)
        @authenticate&.call(request, context, step)
        JSON.parse(@transport.call(context, request).body)
      end
    end
  end
end
