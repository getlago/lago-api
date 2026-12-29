# frozen_string_literal: true

require "json"
require "time"
require "yaml"

# Declarative scenarios: a YAML file describes examples as a `setup` of named
# resources and a list of `steps`, and this library turns it into examples of
# a test framework. The core knows no action, option or matcher of its own:
# extensions register them in a Configuration. README.md documents the format
# and the extension API.
module Scenarist
  # Shown in a failure for an expected key the actual value does not have.
  MISSING = "<missing>"
  NAME = /\A[a-z_][a-z0-9_]*\z/
  REFERENCE = /\A\$(?<name>[a-z_][a-z0-9_]*)(?:\.(?<path>[\w.]+))?\z/
  # A reference inside a text, e.g. `orders/$order.id/lines`.
  PATH_REFERENCE = /\$[a-z_][a-z0-9_]*(?:\.\w+)*/
  # The run number inside a repeated step.
  INDEX = /\$index\b/

  class << self
    # The registered configurations by name.
    def configurations
      @configurations ||= {}
    end

    # Builds a configuration and registers it for the scenario files under `root` that match `pattern`.
    # `cache` (`{dir:, depends_on:}`, see Cache) keeps the loaded files on disk between runs.
    def configure(name, root:, pattern: "**/*.yml", cache: nil, &block)
      raise ConfigurationError, "configuration `#{name}` is already registered" if configurations.key?(name)

      configurations[name] = build(name, root: File.expand_path(root.to_s), pattern:, cache:, &block)
    end

    # Builds a configuration without registering it.
    def build(name = :anonymous, root: nil, pattern: "**/*.yml", cache: nil)
      configuration = Configuration.new(name, root:, pattern:, cache:)
      yield configuration
      configuration.finish
    end

    # The configuration that owns a file: the one with the longest root.
    def configuration_for(file)
      configurations.values.select { |configuration| configuration.owns?(file) }.max_by { |configuration| configuration.root.size }
    end
  end
end

require_relative "scenarist/errors"
require_relative "scenarist/registry"
require_relative "scenarist/step"
require_relative "scenarist/cache"
require_relative "scenarist/configuration"
require_relative "scenarist/lines"
require_relative "scenarist/references"
require_relative "scenarist/matching"
require_relative "scenarist/loader"
require_relative "scenarist/context"
require_relative "scenarist/runner"
require_relative "scenarist/adapters/plain"
require_relative "scenarist/standard"
