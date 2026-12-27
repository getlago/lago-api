# frozen_string_literal: true

module Lago
  # The single list of integration definitions. Each integration registers itself at boot,
  # and generic code reads the list instead of naming an integration.
  module Integrations
    UnknownIntegration = Class.new(StandardError)
    DEFINITIONS = Concurrent::Map.new

    class << self
      def register(name, &block)
        definition = Definition.new(name)
        definition.instance_eval(&block)
        definition.validate!
        DEFINITIONS[definition.name] = definition
      end

      def fetch(name)
        DEFINITIONS.fetch(name.to_s) { raise UnknownIntegration, "No integration registered as #{name}" }
      end

      def find_for(integration)
        return unless integration

        registered.find { it.model == integration.type.to_s }
      end

      def registered
        DEFINITIONS.values
      end

      def unregister(name)
        DEFINITIONS.delete(name.to_s)
      end
    end
  end
end
