# frozen_string_literal: true

module Scenarist
  # Background jobs: after the action of each step, and before its result is bound and compared, the
  # jobs it enqueued run, and the jobs they enqueue. `drain.call(context)` runs them (Jobs::ActiveJob).
  class Jobs
    def initialize(drain:)
      @drain = drain
    end

    def install(config)
      config.after_action { |context, _step, _outcome| @drain.call(context) }
    end
  end
end
