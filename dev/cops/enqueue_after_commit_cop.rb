# frozen_string_literal: true

require "rubocop"

module Cops
  # A job or an email enqueued inside a transaction can run before the commit, or for a change that is rolled back.
  # The transaction can be opened by a caller in another file, so the enqueue methods are flagged everywhere:
  # their after-commit forms enqueue at once outside a transaction, and after the commit inside one.
  class EnqueueAfterCommitCop < ::RuboCop::Cop::Base
    extend ::RuboCop::Cop::AutoCorrector

    MSG = "Use `%<replacement>s`: `%<method>s` inside a transaction, even one opened by a caller, " \
      "can enqueue before the commit."

    REPLACEMENTS = {
      perform_later: "perform_after_commit",
      perform_all_later: "perform_all_after_commit",
      deliver_later: "deliver_after_commit"
    }.freeze
    RESTRICT_ON_SEND = REPLACEMENTS.keys.freeze
    # Blocks whose value their method ignores, so a job enqueued at their end is not read.
    VALUE_IGNORED_BLOCKS = %i[
      transaction with_lock each each_with_index each_slice find_each find_in_batches in_batches tap
    ].freeze

    def self.badge
      @badge ||= ::RuboCop::Cop::Badge.for("Lago/EnqueueAfterCommit") # rubocop:disable ThreadSafety/ClassInstanceVariable
    end

    # A call without a receiver is the class calling itself, as the after-commit forms do.
    # `ActiveJob.perform_all_later` is the call `ApplicationJob.perform_all_later` wraps.
    def on_send(node)
      return unless node.receiver
      return if node.receiver.const_type? && node.receiver.short_name == :ActiveJob
      return if in_after_commit?(node)

      replacement = REPLACEMENTS.fetch(node.method_name)
      message = format(MSG, replacement:, method: node.method_name)

      add_offense(node.loc.selector, message:) do |corrector|
        corrector.replace(node.loc.selector, replacement) unless enqueued_value_read?(node)
      end
    end
    alias_method :on_csend, :on_send

    private

    def in_after_commit?(node)
      node.each_ancestor(:block, :numblock, :itblock).any? { |ancestor| ancestor.method?(:after_commit) }
    end

    # The after-commit forms return nothing, so a call whose value is used is not corrected: its value
    # reaches a variable, an argument, a condition, a `||`, or the end of a block whose value its method
    # uses (`map`). The last statement of a method is not counted, as its callers rarely read it.
    def enqueued_value_read?(node)
      parent = node.parent
      return false if parent.nil?

      case parent.type
      when :begin, :kwbegin
        parent.children.last.equal?(node) && enqueued_value_read?(parent)
      when :if
        parent.condition.equal?(node) || enqueued_value_read?(parent)
      when :block, :numblock, :itblock
        !VALUE_IGNORED_BLOCKS.include?(parent.method_name)
      when :def, :defs
        false
      else
        node.value_used?
      end
    end
  end
end
