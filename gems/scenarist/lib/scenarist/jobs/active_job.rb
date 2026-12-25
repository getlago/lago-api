# frozen_string_literal: true

require "active_job"

module Scenarist
  class Jobs
    # Runs the jobs the ActiveJob test adapter holds, until none is left. A job scheduled for later
    # runs too.
    class ActiveJob
      def call(_context)
        adapter = ::ActiveJob::Base.queue_adapter
        while (job = adapter.enqueued_jobs.shift)
          ::ActiveJob::Base.execute(job.transform_keys(&:to_s))
        end
      end
    end
  end
end
