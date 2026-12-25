# frozen_string_literal: true

# Temporary: the extensions of the scenario runner that do not have their own file yet.
# The library code among them is plain Ruby, and several files are joined here.
# rubocop:disable Rails, Lint/DuplicateRequire

module Scenarios
  # The rules of the Lago scenario files:
  # - a file says `kind: flow`, and starts with a comment: what it checks and the code that decides it;
  # - `pins: [BUG-PLANS-1]` marks a scenario that reproduces a known bug: it expects the correct values
  #   and runs as pending until the bug is fixed. A canary cannot pin a bug.
  class Policies
    PIN = /\A[A-Z]+(-[A-Z]+)*-\d+\z/

    def install(config)
      config.kind "flow"
      config.kind_required = true
      config.policy(stage: :source) do |file, invalid|
        unless File.foreach(file).first.to_s.start_with?("#")
          invalid.call("the file must start with a comment: what it checks and the code that decides it")
        end
      end
      config.key "pins",
        validate: lambda { |pins, at|
          valid = pins.is_a?(Array) && pins.any? && pins.all? { |pin| pin.is_a?(String) && PIN.match?(pin) }
          at.call("`pins` must be a list of bug ids, such as BUG-PLANS-1") unless valid
        },
        metadata: ->(pins) { pins ? {pending: "Known failure: #{pins.join(", ")}"} : {} }
      config.policy { |data, invalid| invalid.call("a canary cannot pin a bug") if data["canary"] && data.key?("pins") }
    end
  end
end
# rubocop:enable Rails, Lint/DuplicateRequire
