# frozen_string_literal: true

require "rails_helper"

RSpec.describe Resolvers::SecurityLogsResolver, clickhouse: true do
  let_it_be(:organization, refind: true) { create_default(:organization) }
  let_it_be(:user) { create_default(:user) }
  let(:query) do
    <<~GQL
      query($toDatetime: ISO8601DateTime!) {
        securityLogs(toDatetime: $toDatetime) {
          collection {
            logId
            logType
            logEvent
            userEmail
          }
          metadata { currentPage, totalCount }
        }
      }
    GQL
  end
  let(:organization) { membership.organization }
  let(:variables) { {toDatetime: Time.current.iso8601} }

  let_it_be(:membership, refind: true) { create_default(:membership) }

  before { organization.update!(premium_integrations: ["security_logs"]) }

  include_context "with clickhouse availability"

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "security_logs:view"

  context "without premium license" do
    it "returns feature_unavailable error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "security_logs:view",
        query:,
        variables:
      )

      expect_graphql_error(result:, message: "feature_unavailable")
    end
  end

  context "when clickhouse is not available", :premium do
    let(:clickhouse_enabled) { nil }

    it "returns feature_unavailable error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "security_logs:view",
        query:,
        variables:
      )

      expect_graphql_error(result:, message: "feature_unavailable")
    end
  end

  context "when security_logs is not enabled", :premium do
    before { organization.update!(premium_integrations: []) }

    it "returns feature_unavailable error" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "security_logs:view",
        query:,
        variables:
      )

      expect_graphql_error(result:, message: "feature_unavailable")
    end
  end

  context "with an invalid toDatetime variable", :premium do
    let(:variables) { {toDatetime: "nope"} }

    it "fails the type validation before the query runs" do
      allow(SecurityLogsQuery).to receive(:call).and_call_original

      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "security_logs:view",
        query:,
        variables:
      )

      expect(result["errors"].map { it["message"] }).to eq(["Variable $toDatetime of type ISO8601DateTime! was provided invalid value"])
      expect(result["data"]).to be_nil
      expect(SecurityLogsQuery).not_to have_received(:call)
    end
  end

  context "when all conditions are met but no events exist", :premium do
    it "returns empty collection" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "security_logs:view",
        query:,
        variables:
      )

      security_logs = result.dig("data", "securityLogs")
      expect(security_logs["collection"]).to eq([])
      expect(security_logs["metadata"]["totalCount"]).to eq(0)
    end
  end

  context "when security logs exist", :premium do
    let(:security_log) { create(:clickhouse_security_log, membership:, logged_at: 1.hour.ago) }

    before { security_log }

    it "returns the collection" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "security_logs:view",
        query:,
        variables:
      )

      security_logs = result.dig("data", "securityLogs")
      expect(security_logs["collection"].size).to eq(1)
      expect(security_logs["collection"].first["logId"]).to eq(security_log.log_id)
      expect(security_logs["metadata"]["totalCount"]).to eq(1)
    end
  end

  context "when a log has NULL map values", :premium do
    let(:query) do
      <<~GQL
        query($toDatetime: ISO8601DateTime!) {
          securityLogs(toDatetime: $toDatetime) {
            collection {
              logId
              resources
              deviceInfo
            }
          }
        }
      GQL
    end

    let(:security_log) do
      create(
        :clickhouse_security_log,
        membership:,
        logged_at: 1.hour.ago,
        log_type: "api_key",
        log_event: "api_key.rotated",
        resources: {"name" => nil, "value_ending" => '{"deleted":"A","added":"B"}'},
        device_info: {"os" => nil, "browser" => "Chrome"}
      )
    end

    before { security_log }

    it "returns the log with null for the NULL values" do
      result = execute_graphql(
        current_user: membership.user,
        current_organization: organization,
        permissions: "security_logs:view",
        query:,
        variables:
      )

      expect(result["errors"]).to be_nil
      entry = result.dig("data", "securityLogs", "collection").find { it["logId"] == security_log.log_id }
      expect(entry).to eq(
        "logId" => security_log.log_id,
        "resources" => {"name" => nil, "value_ending" => {"deleted" => "A", "added" => "B"}},
        "deviceInfo" => {"os" => nil, "browser" => "Chrome"}
      )
    end
  end
end
