# frozen_string_literal: true

module Scenarist
  # References (`$name.path`) inside the values of a step.
  module References
    module_function

    # Every string of a value that starts with `$`.
    def full(value)
      case value
      when Hash then value.each_value.flat_map { |each_value| full(each_value) }
      when Array then value.flat_map { |item| full(item) }
      when String then value.start_with?("$") ? [value] : []
      else []
      end
    end

    # The references inside a text.
    def in_text(text)
      text.to_s.scan(PATH_REFERENCE)
    end

    # The name a reference reads, or nil when it is not a reference.
    def name(reference)
      reference[/\A\$([a-z_][a-z0-9_]*)/, 1]
    end

    # Every string of a value, for a check on each of them.
    def each_string(value, &block)
      case value
      when Hash then value.each_value { |each_value| each_string(each_value, &block) }
      when Array then value.each { |item| each_string(item, &block) }
      when String then yield value
      end
    end
  end
end
