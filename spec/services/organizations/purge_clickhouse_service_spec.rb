# frozen_string_literal: true

require "rails_helper"

RSpec.describe Organizations::PurgeClickhouseService, clickhouse: true do
  subject(:result) { described_class.call(organization_ids:, time_budget:) }

  include_context "with clickhouse availability"

  let(:connection) { Clickhouse::BaseRecord.connection }
  let(:organization_ids) { [SecureRandom.uuid, SecureRandom.uuid] }
  let(:other_organization_id) { SecureRandom.uuid }
  let(:time_budget) { 1.minute }

  # The listed tables of the test database that store rows: the self-hosted dead letter queues are Kafka tables.
  let(:tables) do
    connection.select_values(Clickhouse::BaseRecord.sanitize_sql_array([<<~SQL, Organizations::Purge::CLICKHOUSE_TABLES.keys]))
      SELECT name FROM system.tables WHERE database = currentDatabase() AND name IN (?) AND engine LIKE '%MergeTree' ORDER BY name
    SQL
  end

  before do
    stub_const("#{described_class}::POLL_INTERVAL", 0.05.seconds)
    [*organization_ids, other_organization_id].each { |id| tables.each { insert_row(it, id) } }
  end

  # One row per organization, with every datetime column set to now so that no TTL drops it.
  def insert_row(table, organization_id)
    datetimes = connection.select_values(<<~SQL)
      SELECT name FROM system.columns
      WHERE database = currentDatabase() AND table = '#{table}' AND default_kind = '' AND type LIKE '%DateTime%'
    SQL
    columns = ["organization_id", *datetimes].join(", ")
    values = [connection.quote(organization_id), *datetimes.map { "now()" }].join(", ")

    connection.execute("INSERT INTO #{table} (#{columns}) VALUES (#{values})", format: nil)
  end

  def count(table, ids)
    connection.select_value(Clickhouse::BaseRecord.sanitize_sql_array(["SELECT count() FROM #{table} WHERE organization_id IN (?)", ids])).to_i
  end

  def mutations(table)
    connection.select_value(Clickhouse::BaseRecord.sanitize_sql_array([<<~SQL, table, organization_ids.first])).to_i
      SELECT count() FROM system.mutations WHERE database = currentDatabase() AND table = ? AND position(command, ?) > 0
    SQL
  end

  it "deletes the rows of the organizations from every table, waits for ClickHouse, and keeps the other rows" do
    expect(tables).to include("events_raw", "events_enriched", "activity_logs", "usage_buckets_15m")

    expect(result.finished).to be(true)
    expect(result.deleted_counts).to eq(tables.to_h { ["clickhouse.#{it}", 2] }) # one row per organization
    tables.each do |table|
      expect(count(table, organization_ids)).to eq(0), table
      expect(count(table, [other_organization_id])).to eq(1), table
    end
  end

  context "with the query cache on, as in a job" do
    subject(:result) { Clickhouse::BaseRecord.cache { described_class.call(organization_ids:, time_budget:) } }

    it "sees the rows go, and issues one delete per table" do
      expect(result.finished).to be(true)
      expect(result.deleted_counts).to eq(tables.to_h { ["clickhouse.#{it}", 2] }) # one row per organization
      expect(tables.map { mutations(it) }.uniq).to eq([1])
    end
  end

  it "issues no delete on a rerun" do
    described_class.call(organization_ids:, time_budget:)

    expect { expect(result.finished).to be(true) }.not_to change { mutations("events_raw") }
    expect(result.deleted_counts).to eq({})
  end

  context "when the time budget is spent before ClickHouse has applied the deletes" do
    let(:time_budget) { 0 }

    before { connection.execute("SYSTEM STOP MERGES events_raw") }
    after { connection.execute("SYSTEM START MERGES events_raw") }

    it "is not finished, and the next run waits for the running delete instead of issuing it again" do
      expect(result.finished).to be(false)
      expect(result.deleted_counts).to include("clickhouse.events_raw" => 2)
      expect(count("events_raw", organization_ids)).to eq(2)

      rerun = nil
      expect { rerun = described_class.call(organization_ids:, time_budget:) }.not_to change { mutations("events_raw") }
      expect(rerun.finished).to be(false)
      expect(rerun.deleted_counts).to eq({})

      connection.execute("SYSTEM START MERGES events_raw")
      expect(described_class.call(organization_ids:, time_budget: 1.minute).finished).to be(true)
      expect(count("events_raw", organization_ids)).to eq(0)
    end
  end

  context "when a delete of the organizations is failing" do
    let(:time_budget) { 0.2.seconds }

    # Fails on the part holding the row whose code is `boom`, which ClickHouse keeps retrying.
    before do
      connection.execute(Clickhouse::BaseRecord.sanitize_sql_array([
        "INSERT INTO events_raw (organization_id, code, ingested_at) VALUES (?, 'boom', now())", organization_ids.first
      ]), format: nil)
      connection.execute(Clickhouse::BaseRecord.sanitize_sql_array([
        "ALTER TABLE events_raw DELETE WHERE organization_id IN (?) AND throwIf(code = 'boom') = 0", organization_ids
      ]))

      Timeout.timeout(10) do
        sleep(0.05) until connection.select_value(<<~SQL).to_i.positive?
          SELECT count() FROM system.mutations WHERE database = currentDatabase() AND latest_fail_reason != '' AND command LIKE '%throwIf%'
        SQL
      end
    end

    after do
      connection.execute("KILL MUTATION WHERE database = currentDatabase() AND table = 'events_raw' AND command LIKE '%throwIf%' SYNC")
    end

    it "waits for it without issuing another, and raises a temporary error naming it once the time budget is spent" do
      issued = mutations("events_raw")

      expect { result }.to raise_error(described_class::TemporaryError, /\Amutation mutation_\d+\.txt on events_raw is failing\z/)
      expect(mutations("events_raw")).to eq(issued)
    end
  end

  context "when other mutations mention one of the organizations" do
    let(:time_budget) { 0 }

    # Left running: an update of the organization, and a delete of it alone.
    before do
      connection.execute("SYSTEM STOP MERGES events_raw")
      connection.execute(Clickhouse::BaseRecord.sanitize_sql_array([
        "ALTER TABLE events_raw UPDATE external_customer_id = 'other' WHERE organization_id = ?", organization_ids.first
      ]))
      connection.execute(Clickhouse::BaseRecord.sanitize_sql_array([
        "ALTER TABLE events_raw DELETE WHERE organization_id = ?", organization_ids.first
      ]))
    end

    after do
      connection.execute("SYSTEM START MERGES events_raw")
      connection.execute(Clickhouse::BaseRecord.sanitize_sql_array([
        "KILL MUTATION WHERE database = currentDatabase() AND table = 'events_raw' AND position(command, ?) > 0 SYNC", organization_ids.first
      ]))
    end

    it "takes neither for its delete, and issues its own" do
      expect { result }.to change { mutations("events_raw") }.by(1)
      expect(result.deleted_counts).to include("clickhouse.events_raw" => 2)
    end
  end

  context "when a listed table is neither a MergeTree nor a Kafka table" do
    before do
      allow(connection).to receive(:select_rows).and_call_original
      allow(connection).to receive(:select_rows).with(a_string_including("system.tables"))
        .and_return([["events_dead_letter", "Kafka"], ["events_raw", "Distributed"]])
    end

    it "raises an error naming the table, without deleting anything" do
      expect { result }.to raise_error(described_class::Error, "unsupported engine for events_raw (Distributed)")
      expect(count("events_raw", organization_ids)).to eq(2)
    end
  end

  context "when one of the organizations is not pending deletion" do
    let(:live_organization) { create(:organization) }
    let(:organization_ids) { [SecureRandom.uuid, live_organization.id] }

    it "refuses before deleting anything" do
      expect { result }.to raise_error(described_class::Error, "organizations #{live_organization.id} are not pending deletion")
      expect(mutations("events_raw")).to eq(0)
      expect(count("events_raw", organization_ids)).to eq(2)
    end
  end

  context "when the organizations are pending deletion or already deleted" do
    let(:organization_ids) { [create(:organization, deletion_requested_at: 91.days.ago).id, SecureRandom.uuid] }

    it "deletes their rows" do
      expect(result.finished).to be(true)
      expect(count("events_raw", organization_ids)).to eq(0)
    end
  end

  context "with a dead letter queue storing events in JSON, as in Cloud" do
    let(:queue) { "purge_spec_dead_letter_queue" }

    before do
      stub_const("Organizations::Purge::CLICKHOUSE_TABLES", {queue => "toString(event.organization_id)"})
      connection.execute("CREATE TABLE #{queue} (failed_at DateTime64(3), event JSON) ENGINE = MergeTree ORDER BY failed_at")
      rows = [*organization_ids, other_organization_id].map { {failed_at: "2026-01-01 00:00:00", event: {organization_id: it, code: "api"}}.to_json }
      connection.execute("INSERT INTO #{queue} FORMAT JSONEachRow #{rows.join(" ")}", format: nil)
    end

    after { connection.execute("DROP TABLE IF EXISTS #{queue}") }

    it "deletes the events of the organizations" do
      expect(result.finished).to be(true)
      expect(result.deleted_counts).to eq("clickhouse.#{queue}" => 2)
      expect(connection.select_values("SELECT toString(event.organization_id) FROM #{queue}")).to eq([other_organization_id])
    end
  end

  context "without ClickHouse" do
    let(:clickhouse_enabled) { nil }

    it "deletes nothing" do
      expect(result.finished).to be(true)
      expect(result.deleted_counts).to eq({})
      expect(count("events_raw", organization_ids)).to eq(2)
    end
  end

  context "when ClickHouse cannot be reached" do
    # Below the adapter, which wraps the timeout of a query in an ActiveRecord::ActiveRecordError.
    before { allow(connection).to receive(:execute).and_raise(Net::ReadTimeout) }

    it "raises a temporary error naming the wrapped error class" do
      expect { result }.to raise_error(described_class::TemporaryError, "ClickHouse unreachable: Net::ReadTimeout")
    end
  end

  context "when ClickHouse fails after the deletes are issued" do
    before do
      issued = false
      allow(connection).to receive(:execute).and_wrap_original do |original, sql, *args, **kwargs|
        issued = true if sql.start_with?("ALTER TABLE")
        original.call(sql, *args, **kwargs)
      end
      allow(connection).to receive(:select_all).and_wrap_original do |original, sql, *args, **kwargs|
        raise ActiveRecord::ActiveRecordError, "Response code: 503:\nService Unavailable" if issued

        original.call(sql, *args, **kwargs)
      end
    end

    it "raises with the rows of the deletes it issued" do
      expect { result }.to raise_error(described_class::TemporaryError, "ClickHouse answered 503") do |error|
        expect(error.deleted_counts).to eq(tables.to_h { ["clickhouse.#{it}", 2] }) # one row per organization
      end
    end
  end

  context "when one table is still being applied" do
    let(:time_budget) { 0.3.seconds }
    let(:counted) { [] }

    before do
      stub_const("Organizations::Purge::CLICKHOUSE_TABLES", Organizations::Purge::CLICKHOUSE_TABLES.slice("activity_logs", "events_raw"))
      connection.execute(Clickhouse::BaseRecord.sanitize_sql_array([
        "ALTER TABLE activity_logs DELETE WHERE organization_id IN (?) SETTINGS mutations_sync = 2", organization_ids
      ]))
      connection.execute("SYSTEM STOP MERGES events_raw")
      allow(connection).to receive(:select_value).and_wrap_original do |original, sql, *args, **kwargs|
        counted << sql[/\ASELECT count\(\) FROM (\w+)/, 1]
        original.call(sql, *args, **kwargs)
      end
    end

    after { connection.execute("SYSTEM START MERGES events_raw") }

    it "polls only that table, and counts every table again before finishing" do
      expect(result.finished).to be(false)
      expect(counted.count("activity_logs")).to eq(1)
      expect(counted.count("events_raw")).to be > 1

      connection.execute("SYSTEM START MERGES events_raw")
      counted.clear
      expect(described_class.call(organization_ids:, time_budget: 1.minute).finished).to be(true)
      expect(counted.last(2)).to eq(%w[activity_logs events_raw])
    end
  end

  context "when a delete is applied between the reads of a poll" do
    before do
      applied = false
      # The delete of events_raw is still running when the mutations are read, and applied right after: the count read
      # next is then stale.
      allow(connection).to receive(:select_all).and_wrap_original do |original, sql, *args, **kwargs|
        if !applied && sql.include?("system.mutations")
          ActiveRecord::Result.new(%w[table mutation_id latest_fail_reason], [["events_raw", "mutation_1.txt", ""]])
        else
          original.call(sql, *args, **kwargs)
        end
      end
      allow(connection).to receive(:select_value).and_wrap_original do |original, sql, *args, **kwargs|
        if !applied && sql.start_with?("SELECT count() FROM events_raw")
          applied = true
          2
        else
          original.call(sql, *args, **kwargs)
        end
      end
      connection.execute(Clickhouse::BaseRecord.sanitize_sql_array(["ALTER TABLE events_raw DELETE WHERE organization_id IN (?) SETTINGS mutations_sync = 2", organization_ids]))
    end

    it "does not issue it again" do
      expect(result.finished).to be(true)
      expect(mutations("events_raw")).to eq(1)
      expect(result.deleted_counts).not_to have_key("clickhouse.events_raw")
    end
  end

  context "when the connection breaks during a delete" do
    before { allow(connection).to receive(:execute).and_raise(Errno::EPIPE) }

    it "raises a temporary error naming the error class" do
      expect { result }.to raise_error(described_class::TemporaryError, "ClickHouse unreachable: Errno::EPIPE")
    end
  end

  context "when ClickHouse answers a temporary error code" do
    before do
      allow(connection).to receive(:execute)
        .and_raise(ActiveRecord::ActiveRecordError, "Response code: 500:\nCode: 242. DB::Exception: Table is in readonly mode.")
    end

    it "raises a temporary error naming the code" do
      expect { result }.to raise_error(described_class::TemporaryError, "ClickHouse error 242")
    end
  end

  context "when ClickHouse answers a 5xx with a code outside both lists" do
    before do
      allow(connection).to receive(:execute)
        .and_raise(ActiveRecord::ActiveRecordError, "Response code: 500:\nCode: 1002. DB::Exception: Unknown exception.")
    end

    it "raises a temporary error naming the code" do
      expect { result }.to raise_error(described_class::TemporaryError, "ClickHouse error 1002")
    end
  end

  context "when ClickHouse answers a 5xx with a code that stays a refusal" do
    before do
      allow(connection).to receive(:execute)
        .and_raise(ActiveRecord::ActiveRecordError, "Response code: 500:\nCode: 497. DB::Exception: Not enough privileges.")
    end

    it "raises an error naming the code" do
      expect { result }.to raise_error(described_class::Error, "ClickHouse error 497") do |error|
        expect(error).not_to be_a(described_class::TemporaryError)
      end
    end
  end

  context "when the pool has no ClickHouse connection to give" do
    before { allow(connection).to receive(:execute).and_raise(ActiveRecord::ConnectionTimeoutError, "could not obtain a connection") }

    it "raises a temporary error naming the error class" do
      expect { result }.to raise_error(described_class::TemporaryError, "ClickHouse unreachable: ActiveRecord::ConnectionTimeoutError")
    end
  end

  context "when ClickHouse answers without a code nor a 5xx" do
    before { allow(connection).to receive(:execute).and_raise(ActiveRecord::ActiveRecordError, "Response code: 403:\nForbidden") }

    it "raises an error naming the error class only" do
      expect { result }.to raise_error(described_class::Error, "ClickHouse error ActiveRecord::ActiveRecordError") do |error|
        expect(error).not_to be_a(described_class::TemporaryError)
      end
    end
  end

  context "when a proxy answers a 5xx without a ClickHouse code" do
    before { allow(connection).to receive(:execute).and_raise(ActiveRecord::ActiveRecordError, "Response code: 503:\nService Unavailable") }

    it "raises a temporary error naming the status" do
      expect { result }.to raise_error(described_class::TemporaryError, "ClickHouse answered 503")
    end
  end

  context "when ClickHouse refuses a statement" do
    # An unknown column: ClickHouse quotes the statement, with the ids, in its message.
    before { stub_const("Organizations::Purge::CLICKHOUSE_TABLES", {"events_raw" => "unknown_column"}) }

    it "raises an error naming the ClickHouse error code only" do
      expect { result }.to raise_error(described_class::Error, "ClickHouse error 47") do |error|
        expect(error).not_to be_a(described_class::TemporaryError)
        expect(error.cause.message).to include(organization_ids.first)
      end
    end
  end
end
