# frozen_string_literal: true

# Run with `bundle exec ruby dev/profiling/contract_billing/schedule_workload.rb` under both revisions.
ENV["RAILS_ENV"] ||= "test"
require File.expand_path("../../../config/environment", __dir__)
require "json"

start = Time.utc(2027, 1, 1)
rate_type = Struct.new(:effective_from, :billing_interval_count, :billing_interval_unit)
rates = Array.new(365) { |day| rate_type.new(start + day.days, 1, :month) }
phases = [Billing::Phase.new(code: "standard", billing_interval_cycle_count: nil, rate_override: nil)]
terms = Billing::Terms.new(timing: :arrears, prorated: true, billing_scope: "segment")
repeats = Integer(ENV.fetch("PROFILE_REPEATS", "1"))
schedules = Array.new(30) do
  Billing::RateCards::Schedule.new(
    rates:, phases:, terms:, starts_at: start, anchor_date: start.to_date, timezone: "UTC"
  )
end
action = lambda do
  count = 0
  repeats.times do
    schedules.each do |schedule|
      cursor = start
      365.times do |day|
        obligation = schedule.next_obligation(from: cursor)
        segment = obligation.segments.sole
        expected_end = start + (day + 1).days
        raise "incorrect continuation" unless segment.started_at == cursor && segment.ended_at == expected_end && segment.rate.equal?(rates[day])

        selected = schedule.obligation_at(cursor + 12.hours).segments.sole
        raise "incorrect point selection" unless selected == segment

        cursor = expected_end
        count += 1
      end
    end
  end
  count
end
require "vernier" if ENV["PROFILE_OUTPUT"]
GC.start
gc_before = GC.stat
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
profile = nil
count = nil
if ENV["PROFILE_OUTPUT"]
  profile = Vernier.profile(interval: 1_000, allocation_interval: 0) { count = action.call }
else
  count = action.call
end
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
gc_after = GC.stat
profile&.write(out: ENV.fetch("PROFILE_OUTPUT"))
puts JSON.generate(
  workload: "30 schedules x 365 daily prices, segment-scoped monthly cadence, continuation and point selection",
  repeats:, selections: count * 2, elapsed_seconds: elapsed,
  allocated_objects: gc_after[:total_allocated_objects] - gc_before[:total_allocated_objects],
  gc_cycles: gc_after[:count] - gc_before[:count], profiled: !profile.nil?,
  ruby: RUBY_DESCRIPTION
)
