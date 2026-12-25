# frozen_string_literal: true

module Scenarist
  class Http
    # Sends the requests through the integration session of the running example, as a Rails request spec does.
    class RailsSession
      def call(context, request)
        context.host.process(request.verb.to_sym, request.path, params: request.body, headers: request.headers)
        response = context.host.response
        Response.new(status: response.status, headers: {"Content-Type" => response.media_type.to_s}, body: response.body)
      end
    end
  end
end
