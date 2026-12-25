# frozen_string_literal: true

require "scenarist/time_travel/active_support_clock"

RSpec.describe Scenarist::TimeTravel do
  let(:clock) do
    Class.new do
      attr_reader :events

      def initialize = @events = []

      def travel(_context, time) = (@events << time.utc.iso8601) && (@now = time)

      def now(_context) = @now || Time.utc(2026, 1, 1)

      def reset(_context) = @events << :reset
    end.new
  end
  let(:config) do
    each_clock = clock
    Scenarist.build do |each_config|
      each_config.use Scenarist::Standard
      each_config.use described_class, clock: each_clock
    end
  end

  it "moves the clock before the setup, on a `travel` step and before a step with `at`, then resets it" do
    run_scenario(config, <<~YAML)
      description: x
      at: "2030-01-01T00:00:00Z"
      setup:
        start: { type: value, value: "@now" }
      steps:
        - travel: "@now+1d"
        - value: { value: ["@now", "@now-2h", "@now+30m"] }
          at: "@now+10s"
          as: times
        - expect:
            $start: "2030-01-01T00:00:00Z"
            $times: ["2030-01-02T00:00:10Z", "2030-01-01T22:00:10Z", "2030-01-02T00:30:10Z"]
    YAML

    expect(clock.events).to eq(["2030-01-01T00:00:00Z", "2030-01-02T00:00:00Z", "2030-01-02T00:00:10Z", :reset])
  end

  it "refuses an invalid time at load time" do
    expect { load_scenario(config, "description: x\nsteps:\n  - value: { value: \"@tomorrow\" }\n") }
      .to raise_error(Scenarist::InvalidScenario, /invalid time `@tomorrow`: `@now`, `@now\+10d` or `@now-1h`/)
    expect { load_scenario(config, "description: x\nsteps:\n  - travel: 3\n") }
      .to raise_error(Scenarist::InvalidScenario, /`travel` takes a time/)
    expect { load_scenario(config, "description: x\nat: 3\n") }.to raise_error(Scenarist::InvalidScenario, /at: `travel` takes a time/)
    expect { load_scenario(config, "description: x\nsteps:\n  - value: { value: 1 }\n    at: \"@soon\"\n") }
      .to raise_error(Scenarist::InvalidScenario, /invalid time `@soon`/)
  end

  describe Scenarist::TimeTravel::ActiveSupportClock do
    subject(:clock) { described_class.new }

    let(:context) { Scenarist::Context.new(Scenarist::Scenario.new(config: Scenarist.build {}), host: nil) }

    it "moves the time Ruby reads and lets it run, until it is reset" do
      clock.travel(context, Time.utc(2030, 1, 1))
      first = Time.now

      expect([first.year, Date.today.year, DateTime.now.year]).to eq([2030, 2030, 2030])
      expect(clock.now(context)).to be >= first
      sleep 0.01
      expect(Time.now).to be > first

      clock.reset(context)
      expect(Time.now.year).not_to eq(2030)
    ensure
      clock.reset(context)
    end

    it "uses the time helpers of the running example when it has them" do
      host = Class.new { include ActiveSupport::Testing::TimeHelpers }.new
      context = Scenarist::Context.new(Scenarist::Scenario.new(config: Scenarist.build {}), host:)

      clock.travel(context, Time.utc(2031, 1, 1))
      host.travel_back

      expect(Time.now.year).not_to eq(2031)
    end
  end
end
