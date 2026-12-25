# frozen_string_literal: true

module Scenarist
  # Compares an actual value with an expected one. `project` gives the actual value shaped like the
  # expected one: equal to it when it matches, and readable next to it when it does not. A hash is
  # partial, a list is compared in order, and a hash of matcher keys goes to its registered matcher.
  class Matching
    attr_reader :config

    def initialize(config)
      @config = config
    end

    def project(actual, expected)
      case expected
      when Hash
        matcher = matcher_for(expected)
        matcher ? matcher.project.call(actual, expected, self) : project_hash(actual, expected)
      when Array
        return actual unless actual.is_a?(Array)

        actual.each_with_index.map { |item, index| project(item, expected[index] || expected.last) }
      else
        actual
      end
    end

    def match?(actual, expected)
      project(actual, expected) == expected
    end

    # The matcher a hash stands for: its keys are the name of a matcher, alone or with the keys of its `with`.
    def matcher_for(hash)
      keys = hash.keys.sort
      config.matchers.find do |matcher|
        keys == [matcher.name] || (matcher.with.any? && keys == [matcher.name, *matcher.with].sort)
      end
    end

    # Refuses, at load time, a hash with a `~` key that is no matcher, and what each matcher refuses.
    def validate(value, at)
      case value
      when Hash
        tilde_keys = value.keys.grep(/\A~/)
        matcher = matcher_for(value)
        at.call("`#{tilde_keys.first}` must be one of #{matcher_names.join(", ")}, alone in its hash#{companions}") if tilde_keys.any? && !matcher
        matcher&.validate&.call(value, at, self)
        value.each_value { |each_value| validate(each_value, at) }
      when Array then value.each { |item| validate(item, at) }
      end
    end

    private

    def project_hash(actual, expected)
      return actual unless actual.is_a?(Hash)

      expected.to_h { |key, value| [key, actual.key?(key) ? project(actual[key], value) : MISSING] }
    end

    def matcher_names
      config.matchers.flat_map { |matcher| [matcher.name, *matcher.with] }
    end

    def companions
      notes = config.matchers.flat_map { |matcher| matcher.with.map { |key| "`#{key}` goes with `#{matcher.name}`" } }
      notes.empty? ? "" : " (#{notes.join(", ")})"
    end
  end
end
