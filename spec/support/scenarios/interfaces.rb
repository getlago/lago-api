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

    # The settings of the catalog of actions.yml: a REST action can have an `api_version`, and `call`
    # picks the action of a step.
    def catalog_settings
      rest = Scenarist::Catalog::HttpEntry.new(
        label: "a REST action",
        keys: {"api_version" => ->(version, at) { at.call("`api_version` must be one of #{API_VERSIONS.join(", ")}") unless API_VERSIONS.include?(version) }},
        path: method(:versioned)
      )
      {types: [Scenarist::Catalog::GraphQLEntry.new, rest], pick: self, strip: %w[api_version via]}
    end

    # The action of a name for a step: the REST action of its `api_version`, else of the scenario, and
    # the GraphQL one with `via: graphql`. With `via: graphql` on the file or the test, a name with a
    # GraphQL action runs it, unless the step says `via: rest`. A name with one REST action runs it in
    # any scenario, and a name without a REST action runs its GraphQL one.
    def call(name, actions, step, load)
      graphql, rest = actions.partition { |action| action.key?("graphql") }
      via = step.options.fetch("via") { load.key("via") if graphql.any? }
      if via ? via == "graphql" : rest.empty?
        return graphql.first if graphql.any?

        raise ArgumentError, "`#{name}` has no GraphQL action"
      end
      raise ArgumentError, "`#{name}` has no REST action" if rest.empty?

      requested = step.options["api_version"]
      wanted = requested || load.key("api_version")
      found = rest.find { |action| action["api_version"] == wanted }
      found ||= rest.first if rest.one? && (requested.nil? || rest.first["api_version"].nil?)
      found || raise(ArgumentError, "`#{name}` has no action for api_version #{wanted}")
    end

    # One name holds REST actions of different versions, and one GraphQL action at most.
    def validate(name, actions, invalid)
      graphql, rest = actions.partition { |action| action.key?("graphql") }
      invalid.call("`#{name}` has more than one GraphQL action") if graphql.size > 1
      versions = rest.map { |action| action["api_version"] }
      return if rest.size <= 1 || (versions.all? && versions.uniq.size == versions.size)

      invalid.call("`#{name}` has more than one REST action: each needs its own `api_version`")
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
