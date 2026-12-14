# frozen_string_literal: true

module Middlewares
  class ActivityLogMiddleware < BaseMiddleware
    def call(&block)
      log_kwargs = {after_commit:}.compact

      case action
      when /updated/
        # The log wraps the service to diff the record, so the condition is decided before it runs.
        if produce_activity_log?
          Utils::ActivityLog.produce(record, action, **log_kwargs) { call_next(&block) }
        else
          call_next(&block)
        end

      else
        # Decided after a successful service, so a condition can read what it built (result.invoice).
        call_next(&block).tap do |result|
          Utils::ActivityLog.produce(record, action, **log_kwargs) { result } if result.success? && produce_activity_log?
        end
      end
    end

    def produce_activity_log?
      service_instance.instance_exec(&kwargs[:condition])
    end

    def action
      kwargs[:action]
    end

    def after_commit
      kwargs[:after_commit]
    end

    def record
      service_instance.instance_exec(&kwargs[:record])
    end
  end
end
