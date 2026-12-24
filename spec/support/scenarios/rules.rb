# frozen_string_literal: true

module Scenarios
  # Load-time rules that keep a scenario able to fail:
  # - `pins: [BUG-PLANS-1]` marks a scenario that reproduces a known bug: it
  #   expects the correct values and runs as pending until the bug is fixed;
  # - `canary: { guards:, fails_with: }` marks a scenario built to fail, to
  #   prove that one assertion mechanism still asserts (spec/scenarios/canaries).
  module Rules
    CANARY_KEYS = %w[fails_with guards].freeze
    PIN = /\A[A-Z]+(-[A-Z]+)*-\d+\z/

    def self.check(data, invalid)
      check_canary(data, invalid)
      check_pins(data, invalid)
    end

    def self.check_canary(data, invalid)
      canary = data["canary"]
      return if canary.nil?

      unless canary.is_a?(Hash) && canary.keys.sort == CANARY_KEYS && canary.values.all?(String)
        invalid.call("`canary` takes `guards` (the mechanism) and `fails_with` (a text of the expected failure)")
      end
      invalid.call("a canary cannot pin a bug") if data.key?("pins")
    end

    def self.check_pins(data, invalid)
      return unless data.key?("pins")

      pins = data["pins"]
      return if pins.is_a?(Array) && pins.any? && pins.all? { |pin| pin.is_a?(String) && PIN.match?(pin) }

      invalid.call("`pins` must be a list of bug ids, such as BUG-PLANS-1")
    end
  end
end
