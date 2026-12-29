# frozen_string_literal: true

module Scenarist
  # One step of a scenario, once loaded: the action to run, its argument and options, the name its result is
  # bound under, `collect` (`[name, index]`) for a run of a repeat with `as`, and where it is in the file.
  Step = Struct.new(:action, :args, :options, :name, :collect, :line, :label, keyword_init: true) do
    # A copy with other values: the loader copies a step several times, so the copy builds no hash.
    def with(**changes)
      copy = dup
      changes.each { |member, value| copy[member] = value }
      copy
    end
  end

  # One example of a file: `steps` holds the `setup` resources first (`setup_size` of them), then the steps.
  # `keys` holds the values of the keys extensions declared, and `metadata` what they give to the test framework.
  Scenario = Struct.new(:file, :description, :tags, :keys, :steps, :setup_size, :canary, :metadata, :config,
    keyword_init: true) do
    def key(name)
      keys[name]
    end
  end

  # What an action answers: a value, or an error, in the shape its action gives it, and a message for the
  # case where the step did not expect it.
  Outcome = Struct.new(:value, :error, :message, keyword_init: true) do
    def self.wrap(result)
      result.is_a?(Outcome) ? result : new(value: result)
    end

    def error?
      !error.nil?
    end
  end
end
