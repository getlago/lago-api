# frozen_string_literal: true

module Scenarist
  class RecordedCalls
    # A filter for a recorder: the step takes a list of glob patterns under `argument`, and gives the
    # calls whose `field` matches one of them.
    #
    #   - notifications: { events: [order.*] }
    #
    # `known.call` gives the values the field can have, so that a pattern that matches none of them is
    # refused at load time. `noun` names one of them in that message.
    class Patterns
      def initialize(argument:, field:, known: nil, noun: argument.delete_suffix("s"))
        @argument = argument
        @field = field
        @known = known
        @noun = noun
      end

      def validate(name, args, at)
        args ||= {}
        at.call("`#{name}` takes `#{@argument}`") unless args.is_a?(Hash) && (args.keys - [@argument]).empty?
        patterns = args.fetch(@argument, ["*"])
        at.call("`#{@argument}` takes a list of patterns") unless patterns.is_a?(Array) && patterns.all?(String)
        known = @known&.call
        return unless known

        patterns.each do |pattern|
          at.call("`#{pattern}` matches no #{name} #{@noun}") if known.none? { |value| File.fnmatch(pattern, value) }
        end
      end

      def call(calls, args)
        patterns = (args || {}).fetch(@argument, ["*"])
        calls.select { |call| patterns.any? { |pattern| File.fnmatch(pattern, call[@field].to_s) } }
      end
    end
  end
end
