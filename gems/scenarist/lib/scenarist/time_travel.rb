# frozen_string_literal: true

require "time"

module Scenarist
  # Time: the `travel` step moves the clock, `at` on a step moves it before the step runs, and `at` on
  # the file or a test moves it before the setup. A value `@now`, `@now+10d` or `@now-1h` is the time of
  # the clock when its step runs, in iso8601.
  #
  # `clock` moves the clock the application reads: `travel(context, time)`, `now(context)` and
  # `reset(context)`, which runs after each scenario (TimeTravel::ActiveSupportClock).
  class TimeTravel
    TIME = /\A@now(?:(?<sign>[+-])(?<count>\d+)(?<unit>[smhd]))?\z/
    UNITS = {"s" => 1, "m" => 60, "h" => 3600, "d" => 86_400}.freeze
    TAKES_A_TIME = "takes a time (`@now+31d` or an iso8601 time)"

    def initialize(clock:)
      @clock = clock
    end

    def install(config)
      config.action "travel",
        binds: :explicit,
        validate: ->(step, at, _load) { at.call("`travel` #{TAKES_A_TIME}") unless step.args.is_a?(String) },
        call: lambda { |context, step|
          travel(context, step.args)
          nil
        }
      config.option "at",
        on: :all,
        resolve: false,
        in_setup: "a `setup` resource takes no `at`: put `at` on the file or the test, which moves the clock before the whole setup",
        validate: lambda { |step, time, at, _load|
          at.call("`travel` takes no `at`") if step.action == "travel"
          at.call("`at` #{TAKES_A_TIME}") unless time.is_a?(String)
          validate_time(time, at)
        },
        before: ->(context, _step, time) { travel(context, context.resolve(time)) }
      config.key "at", prelude: ->(time) { [{action: "travel", args: time, label: "at"}] }
      config.resolver "@", validate: method(:validate_time), resolve: method(:resolve)
      config.after_scenario { |context| @clock.reset(context) }
    end

    private

    def travel(context, time)
      @clock.travel(context, Time.iso8601(time))
    end

    def validate_time(value, at)
      at.call("invalid time `#{value}`: `@now`, `@now+10d` or `@now-1h`") if value.start_with?("@") && !TIME.match?(value)
    end

    def resolve(value, context)
      match = TIME.match(value)
      offset = match[:count] ? Integer(match[:count]) * UNITS.fetch(match[:unit]) : 0
      (@clock.now(context).utc + ((match[:sign] == "-") ? -offset : offset)).iso8601
    end
  end
end
