# frozen_string_literal: true

module SentryCronConcern
  extend ActiveSupport::Concern

  included do
    include Sentry::Cron::MonitorCheckIns

    class_attribute :sentry # rubocop:disable ThreadSafety/ClassAndModuleAttributes

    after_perform do
      if ENV["SENTRY_ENABLE_CRONS"] && self.class.sentry.present?
        self.class.sentry_monitor_check_ins(
          slug: self.class.sentry["slug"],
          monitor_config: self.class.build_sentry_monitor_config
        )
      end
    end

    def serialize
      super.tap do |data|
        data["sentry"] = self.class.sentry if self.class.sentry.present?
      end
    end

    def deserialize(job_data)
      super
      self.class.sentry = job_data["sentry"]
    end
  end

  class_methods do
    def set(options)
      if ENV["SENTRY_ENABLE_CRONS"] && options[:sentry].present?
        self.sentry = options[:sentry]
      end

      super
    end

    def build_sentry_monitor_config
      if sentry["interval"]
        # Sentry's shortest unit is the minute. Rounding up never expects a run before it is due.
        Sentry::Cron::MonitorConfig.from_interval(sentry["interval"].fdiv(60).ceil, :minute)
      else
        Sentry::Cron::MonitorConfig.from_crontab(sentry["cron"])
      end
    end
  end
end
