# frozen_string_literal: true

# Makes Utils::ActivityLog available, so an updated log computes its diff.
# Use it with :capture_kafka_messages to keep messages out of Kafka.
RSpec.shared_context "with activity log infrastructure" do
  include_context "with Kafka log infrastructure"

  let(:kafka_activity_logs_topic) { "activity_logs" }

  before { ENV["LAGO_KAFKA_ACTIVITY_LOGS_TOPIC"] = kafka_activity_logs_topic }
end
