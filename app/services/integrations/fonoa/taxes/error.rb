# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      class Error < StandardError
        attr_reader :code

        def initialize(code:, message:)
          @code = code
          super(message)
        end
      end
    end
  end
end
