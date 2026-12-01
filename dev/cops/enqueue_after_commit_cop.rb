# frozen_string_literal: true

require "rubocop"

module Cops
  # A job enqueued inside a transaction can run before the commit, or for a change that is rolled back.
  # The transaction can be opened by a caller in another file, so `perform_later` is flagged everywhere:
  # `perform_after_commit` enqueues at once outside a transaction, and after the commit inside one.
  # `perform_all_later` and `deliver_later` have no after-commit form: they are flagged inside a transaction block.
  class EnqueueAfterCommitCop < ::RuboCop::Cop::Base
    extend ::RuboCop::Cop::AutoCorrector

    MSG = "Use `perform_after_commit`: a job enqueued with `perform_later` inside a transaction, " \
      "even one opened by a caller, can run before the commit."
    MSG_IN_TRANSACTION = "Do not call `%<method>s` inside a transaction: the job can run before the commit. " \
      "Use an `after_commit {}` block."

    RESTRICT_ON_SEND = %i[perform_later perform_all_later deliver_later].freeze
    TRANSACTION_METHODS = %i[transaction with_lock].freeze

    def self.badge
      @badge ||= ::RuboCop::Cop::Badge.for("Lago/EnqueueAfterCommit") # rubocop:disable ThreadSafety/ClassInstanceVariable
    end

    def on_send(node)
      return if in_after_commit?(node)

      if node.method?(:perform_later)
        check_perform_later(node)
      elsif in_transaction?(node)
        add_offense(node.loc.selector, message: format(MSG_IN_TRANSACTION, method: node.method_name))
      end
    end
    alias_method :on_csend, :on_send

    private

    # A call without a receiver is the job class calling itself, as `perform_after_commit` does.
    def check_perform_later(node)
      return unless node.receiver

      add_offense(node.loc.selector) do |corrector|
        corrector.replace(node.loc.selector, "perform_after_commit") unless job_read?(node)
      end
    end

    def in_after_commit?(node)
      node.each_ancestor(:block, :numblock, :itblock).any? { |ancestor| ancestor.method?(:after_commit) }
    end

    def in_transaction?(node)
      node.each_ancestor(:block, :numblock, :itblock, :def, :defs) do |ancestor|
        return false if ancestor.type?(:def, :defs)
        return true if TRANSACTION_METHODS.include?(ancestor.method_name)
      end
      false
    end

    # `perform_after_commit` returns no job.
    def job_read?(node)
      node.parent&.type?(:lvasgn, :ivasgn, :op_asgn, :or_asgn, :and_asgn, :masgn, :send, :csend, :pair, :array, :return)
    end
  end
end
