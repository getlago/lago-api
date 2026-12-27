# frozen_string_literal: true

module Lago
  module Integrations
    # What a provider call can end with, whatever the transport. The message never holds
    # request headers or a raw response body.
    module Errors
      class Error < StandardError
        attr_reader :code

        def initialize(code: "unexpected_error", message: nil)
          @code = code
          super(message || code)
        end
      end

      # The provider understood the request and refused it. Retrying does not help.
      class Refused < Error; end

      # The provider or the aggregator failed in a way that another attempt can fix.
      class Transient < Error; end

      # Something the record depends on does not exist yet, such as the PDF of an invoice.
      class NotReady < Error; end

      # The provider rate limit was reached.
      class Throttled < Error; end
    end
  end
end
