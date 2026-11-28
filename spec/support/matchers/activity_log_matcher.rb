# frozen_string_literal: true

# Records the activity logs `Utils::ActivityLog#produce` decides to send. `produce` is also called
# around services that fail, or with a nil record, and sends nothing then, so a spy on `produce`
# cannot tell whether a log was sent.
module ActivityLogRecorder
  MUTEX = Mutex.new

  Log = Data.define(:object, :activity_type, :options)

  class << self
    def reset
      MUTEX.synchronize do
        @logs = []
        @calls = 0
      end
    end

    def logs
      MUTEX.synchronize { (@logs || []).dup }
    end

    def calls
      MUTEX.synchronize { @calls || 0 }
    end

    def record_call
      MUTEX.synchronize { @calls = (@calls || 0) + 1 }
    end

    def record_log(log)
      MUTEX.synchronize { (@logs ||= []) << log }
    end
  end

  module Produce
    def produce
      ActivityLogRecorder.record_call
      super
    end

    private

    def run_maybe_after_commit(&)
      ActivityLogRecorder.record_log(
        Log.new(
          object:,
          activity_type:,
          options: {after_commit:, activity_id:, changes: given_changes, activity_object: given_activity_object}
        )
      )
      super
    end
  end
end

Utils::ActivityLog.prepend(ActivityLogRecorder::Produce)

RSpec.configure do |config|
  config.before { ActivityLogRecorder.reset }
end

# Checks the activity logs sent through `Utils::ActivityLog.produce`, which `spec/spec_helper.rb`
# spies on. `produce_after_commit` calls `produce` with `after_commit: true`, so `.after_commit`
# covers it.
#
#   expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit
#   expect(Utils::ActivityLog).to have_produced("plan.updated").with(plan).with_options(changes: {...})
#   expect(Utils::ActivityLog).to have_produced.twice
#   expect(Utils::ActivityLog).not_to have_produced("wallet.updated")
#   expect(Utils::ActivityLog).not_to have_produced
#
# A positive match checks the calls to `produce`. Without `.after_commit`, `.not_after_commit` or
# `.with_options`, it expects no options.
# A negated match checks the logs `produce` sent, whatever their object and the options it was not
# given. When the spec stubs `produce`, nothing is sent, so it checks the calls to `produce` instead.
RSpec::Matchers.define :have_produced do |activity_type = nil|
  match(notify_expectation_failures: true) do |actual|
    next false if unknown_type?

    expect(actual).to produce_expectation
  end

  match_when_negated(notify_expectation_failures: true) do |actual|
    next false if unknown_type?

    if ActivityLogRecorder.calls.zero?
      expect(actual).not_to produce_expectation(negated: true)
    else
      @sent_logs = ActivityLogRecorder.logs.select { |log| matches_log?(log) }
      @sent_logs.empty?
    end
  end

  chain :with do |object|
    @object = object
  end

  chain :after_commit do |value = true|
    @after_commit = value
  end

  chain :not_after_commit do
    @after_commit = false
  end

  chain :with_options do |options|
    @options = options
  end

  chain :once do
    @count = 1
  end

  chain :twice do
    @count = 2
  end

  chain :exactly do |count|
    @count = count
  end

  # For `.exactly(n).times`.
  chain :times do
  end

  define_method :unknown_type? do
    # Activity logs of a type missing from this list break the GraphQL activity type enum.
    !activity_type.nil? && !Clickhouse::ActivityLog::ACTIVITY_TYPES.value?(activity_type)
  end

  define_method :expected_options do
    options = {}
    options[:after_commit] = @after_commit unless @after_commit.nil?
    options.merge!(@options) if @options
    options
  end

  define_method :matches_log? do |log|
    values_match = ->(expected, value) { RSpec::Support::FuzzyMatcher.values_match?(expected, value) }

    (activity_type.nil? || log.activity_type == activity_type) &&
      (@object.nil? || values_match.call(@object, log.object)) &&
      expected_options.all? { |key, value| values_match.call(value, log.options[key]) }
  end

  define_method :produce_expectation do |negated: false|
    expectation = have_received(:produce)
    options = expected_options

    if !activity_type.nil? || !@object.nil? || options.any?
      args = [@object.nil? ? anything : @object, activity_type.nil? ? anything : activity_type]
      if options.any?
        args << (negated ? hash_including(options) : options)
      elsif negated
        args << any_args
      end
      expectation = expectation.with(*args)
    end

    @count ? expectation.exactly(@count).times : expectation
  end

  failure_message do
    "'#{activity_type}' is not in Clickhouse::ActivityLog::ACTIVITY_TYPES"
  end

  failure_message_when_negated do
    if unknown_type?
      "'#{activity_type}' is not in Clickhouse::ActivityLog::ACTIVITY_TYPES"
    else
      "expected no #{description.delete_prefix("produce ")}, sent: " +
        @sent_logs.map { |log| "#{log.activity_type} for #{log.object.inspect} with #{log.options.compact.inspect}" }.join("; ")
    end
  end

  description do
    "produce '#{activity_type || "any activity log"}'"
  end
end
