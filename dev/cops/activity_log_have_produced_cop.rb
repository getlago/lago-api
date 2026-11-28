# frozen_string_literal: true

require "rubocop"

module Cops
  # `have_received(:produce)` on `Utils::ActivityLog` does not check that the activity type exists,
  # and a negation without `.with` only refuses a call without arguments. `have_produced` checks the
  # type against `Clickhouse::ActivityLog::ACTIVITY_TYPES` and its negation refuses any call of the type.
  class ActivityLogHaveProducedCop < ::RuboCop::Cop::Base
    MSG = "Check activity logs with `have_produced` instead of `have_received`."

    RESTRICT_ON_SEND = %i[to not_to to_not].freeze

    # Matches `expect(Utils::ActivityLog).to <matcher>`, also with `::Utils`.
    def_node_matcher :expect_activity_log, <<~PATTERN
      (send
        (send nil? :expect (const (const {nil? cbase} :Utils) :ActivityLog))
        {:to :not_to :to_not}
        $_
        ...)
    PATTERN

    def self.badge
      @badge ||= ::RuboCop::Cop::Badge.for("Lago/ActivityLogHaveProduced") # rubocop:disable ThreadSafety/ClassInstanceVariable
    end

    def on_send(node)
      matcher = expect_activity_log(node)
      return unless matcher&.send_type?
      return unless chain_root(matcher).method?(:have_received)

      add_offense(node)
    end

    private

    def chain_root(node)
      node = node.receiver while node.send_type? && node.receiver
      node
    end
  end
end
