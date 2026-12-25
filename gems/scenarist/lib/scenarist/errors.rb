# frozen_string_literal: true

module Scenarist
  class Error < StandardError; end

  # Raised when a scenario file is invalid, before any step runs.
  class InvalidScenario < Error; end

  # Raised when a configuration is invalid, such as a name registered twice.
  class ConfigurationError < Error; end

  # Raised by the plain adapter when a check fails. A test framework adapter raises its own error.
  class Failure < Error; end
end
