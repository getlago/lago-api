# frozen_string_literal: true

module Scenarios
  # The `activity_logs` step: the activity logs the app produced. In a scenario that reads them, they
  # are on, as with Kafka and ClickHouse, and their messages are kept instead of being sent.
  class ActivityLogs
    TOPIC = "scenarios_activity_logs"

    def install(config)
      config.use Scenarist::RecordedCalls.new(
        name: "activity_logs",
        filter: Scenarist::RecordedCalls::Patterns.new(argument: "types", field: "activity_type", known: -> { Clickhouse::ActivityLog::ACTIVITY_TYPES.values }),
        start: ->(context, recorder) { record(context, recorder) if recorder.used?(context) }
      )
    end

    private

    def record(context, recorder)
      Env.merge(context, "LAGO_KAFKA_ACTIVITY_LOGS_TOPIC" => TOPIC)
      keep = ->(message) { recorder.record(context, JSON.parse(message[:payload])) if message[:topic] == TOPIC }
      context.host.instance_exec do
        allow(Utils::ActivityLog).to receive(:available?).and_return(true)
        producer = instance_double(WaterDrop::Producer)
        allow(Karafka).to receive(:producer).and_return(producer)
        allow(producer).to receive(:produce_async) { |message| keep.call(message) }
        allow(producer).to receive(:produce_many_async) { |messages| messages.each { |message| keep.call(message) } }
      end
    end
  end
end
