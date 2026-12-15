# frozen_string_literal: true

module Integrations
  module Fonoa
    module Taxes
      # Raised when Fonoa still answers "calculated" after the commit was accepted.
      class CommitPendingError < StandardError; end
    end
  end
end
