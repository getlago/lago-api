# frozen_string_literal: true

require "json"

module Scenarist
  class RecordedCalls
    # Records the JSON bodies the application posts to a URL, with a WebMock stub of the running example.
    module WebMock
      def self.capture(context, recorder, url)
        context.host.stub_request(:post, url).to_return do |request|
          recorder.record(context, JSON.parse(request.body))
          {status: 200, body: ""}
        end
      end
    end
  end
end
