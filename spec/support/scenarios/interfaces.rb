# frozen_string_literal: true

module Scenarios
  # The interface a step runs through: `api_version` (REST v1 or v2) and `via` (REST or GraphQL), on the
  # file, on a test or on a step that uses an action of actions.yml.
  class Interfaces
    API_VERSIONS = [1, 2].freeze
    # The `via` option of a step: which action of the name it runs.
    VIAS = %w[rest graphql].freeze

    def install(config)
      config.key "api_version",
        default: 1,
        validate: ->(version, at) { at.call("`api_version` must be one of #{API_VERSIONS.join(", ")}") unless API_VERSIONS.include?(version) }
      config.key "via", validate: ->(via, at) { validate_via(via, at) }
      config.option "api_version", on: [:catalog_http]
      config.option "via", on: [:catalog], validate: ->(_step, via, at, _load) { validate_via(via, at) }
    end

    # A path that does not start with `/` is relative to the api_version of the scenario.
    def base_path(context, _step)
      "/api/v#{context.scenario.key("api_version")}/"
    end

    # How actions.yml picks the action of a name: a step runs the REST action of its `api_version`, else
    # of the scenario, and the GraphQL one with `via: graphql`. With `via: graphql` on the file or the
    # test, an action with a GraphQL action runs it, unless the step says `via: rest`.
    def catalog_settings
      {
        variant: {
          key: "api_version",
          values: API_VERSIONS,
          requested: ->(step, _load) { step.options["api_version"] },
          default: ->(_step, load) { load.key("api_version") }
        },
        interface: ->(step, load, has_graphql) { step.options.fetch("via") { load.key("via") if has_graphql } },
        path: method(:versioned),
        strip: %w[api_version via]
      }
    end

    private

    def validate_via(via, at)
      at.call("`via` must be one of #{VIAS.join(", ")}") unless VIAS.include?(via)
    end

    # A path under /api/ is kept; any other is relative to `api_version`, or
    # to the api_version of the scenario when the action gives none.
    def versioned(path, entry)
      return path if path.start_with?("/api/")

      path = path.delete_prefix("/")
      entry["api_version"] ? "/api/v#{entry["api_version"]}/#{path}" : path
    end
  end
end
