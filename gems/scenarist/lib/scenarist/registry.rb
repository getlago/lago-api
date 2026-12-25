# frozen_string_literal: true

module Scenarist
  # The definitions of one kind (actions, options, matchers...) by name, in registration order.
  # A name has one owner: a second registration raises.
  class Registry
    include Enumerable

    def initialize(kind)
      @kind = kind
      @entries = {}
    end

    def register(definition)
      existing = @entries[definition.name]
      if existing
        raise ConfigurationError,
          "#{@kind} `#{definition.name}` is already registered by #{existing.owner} (second: #{definition.owner})"
      end

      @entries[definition.name] = definition
    end

    def [](name)
      @entries[name]
    end

    def key?(name)
      @entries.key?(name)
    end

    def names
      @entries.keys
    end

    def each(&block)
      @entries.each_value(&block)
    end

    def freeze
      @entries.freeze
      super
    end
  end
end
