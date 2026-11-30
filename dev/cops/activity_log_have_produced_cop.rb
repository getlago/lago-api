# frozen_string_literal: true

require "rubocop"

module Cops
  # Specs check activity logs with `have_produced`, which reads the logs `Utils::ActivityLog` really
  # sent: a log is skipped when the wrapped service fails, and a log after commit waits for the commit.
  # `have_received` only sees the calls to `produce`, and a stub of `produce` or `produce_after_commit`
  # stops the logs from being sent, so `have_produced` sees none.
  # `available?` can still be stubbed, to send the logs to Kafka.
  class ActivityLogHaveProducedCop < ::RuboCop::Cop::Base
    MSG = "Check activity logs with `have_produced` instead of `have_received`."
    MSG_STUB = "Do not stub `Utils::ActivityLog.%<method>s`: `have_produced` reads the logs it sends."

    STUBBED_METHODS = %i[produce produce_after_commit].freeze
    RESTRICT_ON_SEND = %i[to not_to to_not].freeze

    # Matches `expect(Utils::ActivityLog).to <matcher>` and `allow(...)`, also with `::Utils`.
    def_node_matcher :activity_log_expectation, <<~PATTERN
      (send
        (send nil? ${:expect :allow} (const (const {nil? cbase} :Utils) :ActivityLog))
        {:to :not_to :to_not}
        $_
        ...)
    PATTERN

    def self.badge
      @badge ||= ::RuboCop::Cop::Badge.for("Lago/ActivityLogHaveProduced") # rubocop:disable ThreadSafety/ClassInstanceVariable
    end

    def on_send(node)
      _, matcher = activity_log_expectation(node)
      matcher = matcher.send_node if matcher&.block_type?
      return unless matcher&.send_type?

      root = chain_root(matcher)
      if root.method?(:have_received)
        add_offense(node)
      elsif root.method?(:receive) && stubbed_method(root)
        add_offense(node, message: format(MSG_STUB, method: stubbed_method(root)))
      end
    end

    private

    def chain_root(node)
      node = node.receiver while node.send_type? && node.receiver
      node
    end

    def stubbed_method(receive_node)
      name = receive_node.first_argument
      return unless name&.sym_type?

      name.value if STUBBED_METHODS.include?(name.value)
    end
  end
end
