# frozen_string_literal: true

# Records the activity logs that `Utils::ActivityLog#produce` sends. A log of `after_commit: true` is
# recorded once its transaction commits, so a rolled back transaction records nothing. `changes` is the
# diff the log sends: the one given to `produce`, or the one its block computed for an updated type.
# `produce` is also called around services that fail, or with a nil record, and sends nothing then.
module ActivityLogRecorder
  MUTEX = Mutex.new

  Log = Data.define(:object, :activity_type, :options)

  # The options `with_options` checks. `after_commit` has its own chain.
  CHECKED_OPTIONS = %i[changes activity_object activity_id].freeze

  class << self
    def reset
      MUTEX.synchronize { @logs = [] }
    end

    def logs
      MUTEX.synchronize { (@logs || []).dup }
    end

    def record(log)
      MUTEX.synchronize { (@logs ||= []) << log }
    end
  end

  module Produce
    private

    # Runs where `produce` sends the log, after the commit for `after_commit: true`. `changes` is the
    # diff the log sends.
    def produce_with_diff(changes)
      ActivityLogRecorder.record(
        Log.new(
          object:,
          activity_type:,
          options: {after_commit:, activity_id:, changes: object_changes(changes), activity_object: given_activity_object}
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

# Checks the activity logs that `Utils::ActivityLog` sent. `produce_after_commit` sends with
# `after_commit: true`, so `.after_commit` covers it.
#
#   expect(Utils::ActivityLog).to have_produced("wallet.created").with(wallet).after_commit
#   expect(Utils::ActivityLog).to have_produced("plan.updated").with(plan).with_options(changes: {...})
#   expect(Utils::ActivityLog).to have_produced.twice
#   expect(Utils::ActivityLog).not_to have_produced("wallet.updated")
#   expect(Utils::ActivityLog).not_to have_produced
#
# A positive match of a type without `.after_commit` expects a log sent right away (`after_commit: false`).
# A negated match refuses any log of the type, whatever the options it was not given.
# Other options (`changes:`, `activity_object:`, `activity_id:`) are checked only when given. Any other key,
# a count in a negation, or a target other than `Utils::ActivityLog` raises an ArgumentError.
RSpec::Matchers.define :have_produced do |activity_type = nil|
  match do |actual|
    check_target!(actual)
    next false if unknown_type?

    # A bare count (`have_produced.twice`) counts every log, whenever it was sent.
    default = activity_type.nil? ? nil : false
    @matching_logs = ActivityLogRecorder.logs.select { |log| matches_log?(log, after_commit_default: default) }
    @count ? @matching_logs.size == @count : @matching_logs.any?
  end

  match_when_negated do |actual|
    check_target!(actual)
    # `not_to have_produced.once` reads as "not exactly once", but would check that no log was sent.
    raise ArgumentError, "have_produced does not take a count in a negation" if @count
    next false if unknown_type?

    @matching_logs = ActivityLogRecorder.logs.select { |log| matches_log?(log, after_commit_default: nil) }
    @matching_logs.empty?
  end

  chain :with do |object|
    # produce sends nothing for a nil record, and a nil @object means "any record".
    raise ArgumentError, "have_produced.with expects a record, got nil" if object.nil?

    @object = object
  end

  chain :after_commit do |value = true|
    @after_commit = value
  end

  chain :not_after_commit do
    @after_commit = false
  end

  chain :with_options do |options|
    unknown = options.keys.map(&:to_sym) - ActivityLogRecorder::CHECKED_OPTIONS
    if unknown.any?
      raise ArgumentError, "have_produced cannot check #{unknown.join(", ")} with with_options " \
        "(use .after_commit for after_commit)"
    end

    @options = options.transform_keys(&:to_sym)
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

  define_method :check_target! do |actual|
    return if actual == Utils::ActivityLog

    raise ArgumentError, "have_produced reads the logs of Utils::ActivityLog, not #{actual.inspect}"
  end

  define_method :unknown_type? do
    # Activity logs of a type missing from this list break the GraphQL activity type enum.
    !activity_type.nil? && !Clickhouse::ActivityLog::ACTIVITY_TYPES.value?(activity_type)
  end

  define_method :matches_log? do |log, after_commit_default:|
    options = {}
    after_commit = @after_commit.nil? ? after_commit_default : @after_commit
    options[:after_commit] = after_commit unless after_commit.nil?
    options.merge!(@options) if @options

    (activity_type.nil? || log.activity_type == activity_type) &&
      (@object.nil? || RSpec::Support::FuzzyMatcher.values_match?(@object, log.object)) &&
      options.all? { |key, value| RSpec::Support::FuzzyMatcher.values_match?(value, log.options[key]) }
  end

  define_method :describe_logs do |logs|
    return "none" if logs.empty?

    logs.map { |log| "#{log.activity_type} for #{log.object.inspect} with #{log.options.compact.inspect}" }.join("; ")
  end

  failure_message do
    next "'#{activity_type}' is not in Clickhouse::ActivityLog::ACTIVITY_TYPES" if unknown_type?

    expected = @count ? "#{@count} time(s), got #{@matching_logs.size}" : "at least once"
    "expected to #{description} #{expected}. Sent logs: #{describe_logs(ActivityLogRecorder.logs)}"
  end

  failure_message_when_negated do
    next "'#{activity_type}' is not in Clickhouse::ActivityLog::ACTIVITY_TYPES" if unknown_type?

    "expected not to #{description}. Sent logs: #{describe_logs(@matching_logs)}"
  end

  description do
    text = "produce '#{activity_type || "any activity log"}'"
    text += " for #{@object.inspect}" unless @object.nil?
    text += " with after_commit: #{@after_commit}" unless @after_commit.nil?
    text += " with #{@options.inspect}" if @options
    text
  end
end
