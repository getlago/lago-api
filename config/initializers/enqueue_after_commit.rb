# frozen_string_literal: true

# Gives configured jobs (`SomeJob.set(wait: 30.seconds)`) the `perform_after_commit` of ApplicationJob.
module ConfiguredJobAfterCommit
  def perform_after_commit(...)
    AfterCommitEverywhere.after_commit do
      perform_later(...)
    end
  end
end

# Delivers an email once the transaction commits, or at once outside a transaction.
# A rollback drops the email.
module MessageDeliveryAfterCommit
  def deliver_after_commit(...)
    AfterCommitEverywhere.after_commit do
      deliver_later(...)
    end
  end
end

ActiveSupport.on_load(:active_job) do
  ActiveJob::ConfiguredJob.include(ConfiguredJobAfterCommit)
end

ActiveSupport.on_load(:action_mailer) do
  ActionMailer::MessageDelivery.include(MessageDeliveryAfterCommit)
end
