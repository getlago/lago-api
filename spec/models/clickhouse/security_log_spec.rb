# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clickhouse::SecurityLog, clickhouse: true do
  subject(:security_log) { create(:clickhouse_security_log) }

  let_it_be(:organization) { create_default(:organization) }

  describe "associations" do
    it do
      expect(security_log).to belong_to(:organization)
      expect(security_log).to belong_to(:user).optional
      expect(security_log).to belong_to(:api_key).optional
    end
  end

  it "reads the security_logs table, which has no primary key" do
    expect(described_class.table_name).to eq("security_logs")
    expect(described_class.primary_key).to be_nil
  end

  describe "default scope" do
    let(:recent_log) { create(:clickhouse_security_log, logged_at: (Organization::SECURITY_LOGS_RETENTION_DAYS - 1).days.ago) }
    let(:expired_log) { create(:clickhouse_security_log, logged_at: (Organization::SECURITY_LOGS_RETENTION_DAYS + 1).days.ago) }

    before do
      recent_log
      expired_log
    end

    it "hides the logs older than the retention period" do
      expect(described_class.find_by(log_id: recent_log.log_id)).to be_present
      expect(described_class.find_by(log_id: expired_log.log_id)).to be_nil
      expect(described_class.unscoped.find_by(log_id: expired_log.log_id)).to be_present
    end
  end

  describe "#ensure_log_id" do
    it "sets the log_id if it is not set" do
      expect(security_log.log_id).to be_present
    end
  end

  describe "#resources" do
    subject(:security_log) do
      create(:clickhouse_security_log, resources: {
        "email" => "test@example.com",
        "roles" => '["admin", "finance"]',
        "name" => '{"deleted":"A","added":"B"}'
      })
    end

    it "deserializes nested JSON string values" do
      log = described_class.find_by(log_id: security_log.log_id)

      expect(log.resources).to eq({
        "email" => "test@example.com",
        "roles" => %w[admin finance],
        "name" => {"deleted" => "A", "added" => "B"}
      })
    end

    context "when a value is NULL" do
      subject(:security_log) do
        create(:clickhouse_security_log, log_event: "api_key.rotated", resources: {
          "name" => nil,
          "value_ending" => '{"deleted":"A","added":"B"}'
        })
      end

      it "returns nil for that value and parses the others" do
        log = described_class.find_by(log_id: security_log.log_id)

        expect(log.resources).to eq({
          "name" => nil,
          "value_ending" => {"deleted" => "A", "added" => "B"}
        })
      end
    end

    context "when a value is an empty string" do
      subject(:security_log) do
        create(:clickhouse_security_log, resources: {"name" => "", "email" => "test@example.com"})
      end

      it "keeps the empty string" do
        log = described_class.find_by(log_id: security_log.log_id)

        expect(log.resources).to eq({"name" => "", "email" => "test@example.com"})
      end
    end
  end

  describe "#device_info" do
    subject(:security_log) do
      create(:clickhouse_security_log, device_info: {
        "browser" => "Chrome",
        "resolution" => '{"width":1920,"height":1080}'
      })
    end

    it "deserializes nested JSON string values" do
      log = described_class.find_by(log_id: security_log.log_id)

      expect(log.device_info).to eq({
        "browser" => "Chrome",
        "resolution" => {"width" => 1920, "height" => 1080}
      })
    end

    context "when a value is NULL" do
      subject(:security_log) do
        create(:clickhouse_security_log, device_info: {
          "os" => nil,
          "browser" => "Chrome",
          "resolution" => '{"width":1920,"height":1080}'
        })
      end

      it "returns nil for that value and parses the others" do
        log = described_class.find_by(log_id: security_log.log_id)

        expect(log.device_info).to eq({
          "os" => nil,
          "browser" => "Chrome",
          "resolution" => {"width" => 1920, "height" => 1080}
        })
      end
    end
  end
end
