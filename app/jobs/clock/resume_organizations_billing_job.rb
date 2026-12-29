# frozen_string_literal: true

module Clock
  # Settles again the pauses whose job failed or was never enqueued: their organization bills nothing until then.
  class ResumeOrganizationsBillingJob < ClockJob
    unique :until_executed, on_conflict: :log

    def perform
      OrganizationBillingPause.catching_up.find_each do |billing_pause|
        Organizations::ResumeBillingJob.perform_later(billing_pause)
      end
    end
  end
end
