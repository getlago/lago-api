# frozen_string_literal: true

# Gives configured jobs (`SomeJob.set(wait: 30.seconds)`) the `perform_after_commit` of ApplicationJob.
module ConfiguredJobAfterCommit
  def perform_after_commit(...)
    AfterCommitEverywhere.after_commit do
      perform_later(...)
    end
  end
end

ActiveSupport.on_load(:active_job) do
  ActiveJob::ConfiguredJob.include(ConfiguredJobAfterCommit)
end
