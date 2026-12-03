# frozen_string_literal: true

require "rubocop"

module Cops
  # `ApplicationJob.perform_all_later` and `perform_all_after_commit` include a runtime guard that
  # raises an `ArgumentError` when any of the jobs have uniqueness enabled. Stubbing them in specs
  # silences that guard, defeating its purpose. Stub `ActiveJob.perform_all_later` directly or use
  # `have_enqueued_job` matchers instead.
  class StubPerformAllLaterCop < ::RuboCop::Cop::Base
    MSG = "Avoid stubbing `perform_all_later` or `perform_all_after_commit` on `ApplicationJob` as it silences the runtime uniqueness guard."

    # Matches:
    #   allow(ApplicationJob).to receive(:perform_all_later)
    #   expect(ApplicationJob).to have_received(:perform_all_later)
    #   expect(ApplicationJob).not_to have_received(:perform_all_later)
    #   allow(ApplicationJob).to receive(:perform_all_after_commit)
    def_node_matcher :stub_perform_all_later?, <<~PATTERN
      (send
        (send nil? {:allow :expect} (const nil? :ApplicationJob))
        {:to :not_to :to_not}
        (send nil? {:receive :have_received} (sym {:perform_all_later :perform_all_after_commit}))
        ...)
    PATTERN

    def self.badge
      @badge ||= ::RuboCop::Cop::Badge.for("Lago/StubPerformAllLater") # rubocop:disable ThreadSafety/ClassInstanceVariable
    end

    def on_send(node)
      return unless stub_perform_all_later?(node)

      add_offense(node)
    end
  end
end
