# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "recipes:realtime_usage serving tasks", :premium, clickhouse: {clean_before: true} do # rubocop:disable RSpec/DescribeClass
  subject(:invoke) { task.invoke }

  let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: %w[realtime_usage]) }
  let(:ingestion_started_at) { Time.utc(2026, 12, 10, 10) }
  let(:serving_starts_at) { nil }

  before do
    Rake.application.rake_require("tasks/recipes/realtime_usage")
    Rake::Task.define_task(:environment)
    task.reenable

    travel_to(Time.utc(2026, 12, 17))
    allow(Events::Stores::StoreFactory).to receive(:supports_clickhouse?).and_return(true)
    allow(ApiKeys::CacheService).to receive(:expire_all_cache)
    organization.update!(realtime_usage_ingestion_started_at: ingestion_started_at, realtime_usage_serving_starts_at: serving_starts_at)
  end

  def stub_stdin(*responses)
    allow($stdin).to receive(:gets).and_return(*responses.map { "#{it}\n" })
  end

  describe "open_serving" do
    let(:task) { Rake::Task["recipes:realtime_usage:open_serving"] }
    let(:recovery) { "" }
    let(:date) { "" }

    before { stub_stdin(organization.id, "y", recovery, date, "y") }

    it "serves from one hour after the ingestion started by default" do
      expect { invoke }.to output(/DONE/).to_stdout

      expect(organization.reload.realtime_usage_serving_starts_at).to eq(Time.utc(2026, 12, 10, 11))
      expect(ApiKeys::CacheService).to have_received(:expire_all_cache).with(organization)
    end

    context "with a later date" do
      let(:date) { "2026-12-15 00:00:00" }

      it "serves from that date" do
        expect { invoke }.to output.to_stdout

        expect(organization.reload.realtime_usage_serving_starts_at).to eq(Time.utc(2026, 12, 15))
      end
    end

    context "with a date within the hour after the ingestion started" do
      let(:date) { "2026-12-10 10:59:59" }

      it "refuses" do
        expect { invoke }.to raise_error(SystemExit).and output(/Refused: the buckets are complete from 2026-12-10T11:00:00Z/).to_stderr.and output.to_stdout
        expect(organization.reload.realtime_usage_serving_starts_at).to be_nil
      end
    end

    context "with an invalid date" do
      let(:date) { "soon" }

      it "aborts" do
        expect { invoke }.to raise_error(SystemExit).and output(/Invalid timestamp: soon/).to_stderr.and output.to_stdout
      end
    end

    context "when the pipeline recovered from a gap" do
      let(:recovery) { "2026-12-12 08:00:00" }

      before { stub_stdin(organization.id, "y", recovery, "y", date, "y") }

      it "records the recovery as the start of the ingestion and serves from one hour after it" do
        expect { invoke }.to output.to_stdout

        expect(organization.reload).to have_attributes(
          realtime_usage_ingestion_started_at: Time.utc(2026, 12, 12, 8),
          realtime_usage_serving_starts_at: Time.utc(2026, 12, 12, 9)
        )
      end

      context "when serving is not opened" do
        before { stub_stdin(organization.id, "y", recovery, "y", date, "n") }

        it "keeps the recovery recorded, for the parity comparison" do
          expect { invoke }.to raise_error(SystemExit).and output.to_stderr.and output.to_stdout

          expect(organization.reload).to have_attributes(
            realtime_usage_ingestion_started_at: Time.utc(2026, 12, 12, 8),
            realtime_usage_serving_starts_at: nil
          )
        end
      end

      context "when serving is open from before the recovery" do
        let(:serving_starts_at) { Time.utc(2026, 12, 11) }

        it "refuses until serving is closed" do
          expect { invoke }.to raise_error(SystemExit).and output(/serving is open from 2026-12-11T00:00:00Z.*close_serving first/).to_stderr.and output.to_stdout

          expect(organization.reload).to have_attributes(
            realtime_usage_ingestion_started_at: ingestion_started_at,
            realtime_usage_serving_starts_at: Time.utc(2026, 12, 11)
          )
        end
      end

      context "when serving is open from one hour after the recovery" do
        let(:serving_starts_at) { Time.utc(2026, 12, 12, 9) }

        it "records the recovery" do
          expect { invoke }.to output.to_stdout

          expect(organization.reload.realtime_usage_ingestion_started_at).to eq(Time.utc(2026, 12, 12, 8))
        end
      end

      context "when the recovery is not recorded" do
        before { stub_stdin(organization.id, "y", recovery, "n") }

        it "changes nothing" do
          expect { invoke }.to raise_error(SystemExit).and output.to_stderr.and output.to_stdout

          expect(organization.reload).to have_attributes(
            realtime_usage_ingestion_started_at: ingestion_started_at,
            realtime_usage_serving_starts_at: nil
          )
        end
      end

      context "with an event received before the recovery and dated after it" do
        before do
          create(:clickhouse_events_enriched, organization_id: organization.id,
            enriched_at: Time.utc(2026, 12, 11), timestamp: Time.utc(2026, 12, 13))
        end

        it "serves from one hour after that event" do
          expect { invoke }.to output.to_stdout

          expect(organization.reload.realtime_usage_serving_starts_at).to eq(Time.utc(2026, 12, 13, 1))
        end
      end
    end

    ["2026-12-01 00:00:00", "2026-12-18 00:00:00"].each do |invalid_recovery|
      context "with a recovery at #{invalid_recovery}, outside the ingestion" do
        let(:recovery) { invalid_recovery }

        it "refuses rather than ignoring the gap" do
          expect { invoke }.to raise_error(SystemExit).and output(/Refused: the recovery time/).to_stderr.and output.to_stdout
          expect(organization.reload.realtime_usage_serving_starts_at).to be_nil
        end
      end
    end

    context "when serving is already open from a later date" do
      let(:serving_starts_at) { Time.utc(2026, 12, 13) }

      it "warns that a gap may lie between the two dates" do
        expect { invoke }.to output(/earlier than the current serving date/).to_stdout
      end
    end

    context "when the organization is on the product events pipeline" do
      let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: %w[realtime_usage product_catalog]) }

      before do
        ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw"
        create(:clickhouse_product_events_enriched, organization_id: organization.id,
          enriched_at: ingestion_started_at - 1.day, timestamp: Time.utc(2026, 12, 14))
      end

      after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

      it "reads the events dated ahead from the product events" do
        expect { invoke }.to output.to_stdout

        expect(organization.reload.realtime_usage_serving_starts_at).to eq(Time.utc(2026, 12, 14, 1))
      end
    end

    context "when the organization reads the postgres events store" do
      let(:organization) { create(:organization, feature_flags: %w[realtime_usage]) }

      it "aborts, as nothing would be served" do
        expect { invoke }.to raise_error(SystemExit).and output(/still reads the Postgres events store/).to_stderr.and output.to_stdout
        expect(organization.reload.realtime_usage_serving_starts_at).to be_nil
      end
    end

    context "when the flag is removed while the task waits for an answer" do
      before do
        answers = [organization.id, "y", recovery, date]
        allow($stdin).to receive(:gets) do
          if answers.any?
            "#{answers.shift}\n"
          else
            Organization.find(organization.id).disable_feature_flag!(:realtime_usage)
            "y\n"
          end
        end
      end

      it "aborts" do
        expect { invoke }.to raise_error(SystemExit).and output(/restarted or stopped meanwhile/).to_stderr.and output.to_stdout
        expect(organization.reload.realtime_usage_serving_starts_at).to be_nil
      end
    end

    context "when the start of the ingestion was not recorded" do
      let(:ingestion_started_at) { nil }

      it "says to add the flag again" do
        expect { invoke }.to raise_error(SystemExit).and output(/remove the realtime_usage flag, then add it back/).to_stderr.and output.to_stdout
      end
    end

    context "when the organization dates events ahead" do
      before do
        create(:clickhouse_events_enriched, organization_id: organization.id,
          enriched_at: ingestion_started_at - 20.days, timestamp: ingestion_started_at + 1.day)
        # Live event of the first hour
        create(:clickhouse_events_enriched, organization_id: organization.id,
          enriched_at: ingestion_started_at + 30.minutes, timestamp: ingestion_started_at + 30.minutes)
        # Received once the buckets were complete, so present in them whatever its date
        create(:clickhouse_events_enriched, organization_id: organization.id,
          enriched_at: ingestion_started_at + 2.hours, timestamp: ingestion_started_at + 30.days)
        create(:clickhouse_events_enriched, organization_id: create(:organization).id,
          enriched_at: ingestion_started_at - 1.day, timestamp: ingestion_started_at + 30.days)
      end

      it "serves from one hour after the latest event the buckets can miss" do
        expect { invoke }.to output(/the buckets may miss: 2026-12-11T10:00:00Z/).to_stdout

        expect(organization.reload.realtime_usage_serving_starts_at).to eq(Time.utc(2026, 12, 11, 11))
      end

      context "with a date before the recommended one" do
        let(:date) { "2026-12-11 00:00:00" }

        it "warns, then applies it" do
          expect { invoke }.to output(/Events dated ahead may be missing/).to_stdout

          expect(organization.reload.realtime_usage_serving_starts_at).to eq(Time.utc(2026, 12, 11))
        end
      end
    end

    context "when the organization does not have the flag" do
      let(:organization) { create(:organization, clickhouse_events_store: true) }

      it "aborts" do
        expect { invoke }.to raise_error(SystemExit).and output(/add the realtime_usage flag first/).to_stderr.and output.to_stdout
        expect(organization.reload.realtime_usage_serving_starts_at).to be_nil
      end
    end

    context "when the confirmation is declined" do
      before { stub_stdin(organization.id, "y", recovery, date, "n") }

      it "changes nothing" do
        expect { invoke }.to raise_error(SystemExit).and output.to_stderr.and output.to_stdout
        expect(organization.reload.realtime_usage_serving_starts_at).to be_nil
      end
    end
  end

  describe "close_serving" do
    let(:task) { Rake::Task["recipes:realtime_usage:close_serving"] }
    let(:serving_starts_at) { Time.utc(2026, 12, 11) }

    before { stub_stdin(organization.id, "y", "y") }

    it "stops serving and keeps the ingestion date" do
      expect { invoke }.to output(/DONE/).to_stdout

      expect(organization.reload).to have_attributes(
        realtime_usage_serving_starts_at: nil,
        realtime_usage_ingestion_started_at: ingestion_started_at
      )
      expect(ApiKeys::CacheService).to have_received(:expire_all_cache).with(organization)
    end

    context "when serving is not open" do
      let(:serving_starts_at) { nil }

      it "aborts" do
        expect { invoke }.to raise_error(SystemExit).and output(/Serving is not open/).to_stderr.and output.to_stdout
      end
    end
  end

  describe "coverage" do
    let(:task) { Rake::Task["recipes:realtime_usage:coverage"] }
    let(:serving_starts_at) { Time.utc(2026, 12, 13) }
    let(:customer) { create(:customer, organization:) }
    let(:monthly_plan) { create(:plan, organization:, interval: "monthly") }
    let(:yearly_plan) { create(:plan, organization:, interval: "yearly") }

    before do
      [monthly_plan, yearly_plan].each { create(:standard_charge, organization:, plan: it) }
      create(:subscription, organization:, customer:, plan: monthly_plan, started_at: Time.utc(2026, 12, 14))
      create(:subscription, organization:, customer:, plan: monthly_plan, started_at: Time.utc(2026, 12, 12))
      create(:subscription, organization:, customer:, plan: monthly_plan, started_at: Time.utc(2026, 1, 1))
      create(:subscription, organization:, customer:, plan: yearly_plan, started_at: Time.utc(2026, 1, 1))
      create(:subscription, organization:, customer:, plan: create(:plan, organization:), started_at: Time.utc(2026, 1, 1))
      stub_stdin(organization.id, "y", "")
    end

    it "reports the covered windows of the subscriptions with charges, by period" do
      expect { invoke }.to output(
        a_string_including("Windows covered: 1/4 (25.0%)", "  monthly: 1/3 (33.3%)", "  yearly: 0/1 (0.0%)")
      ).to_stdout
    end

    context "when a yearly plan bills its charges monthly" do
      let(:yearly_plan) { create(:plan, organization:, interval: "yearly", bill_charges_monthly: true) }

      it "reports it apart from the yearly windows" do
        expect { invoke }.to output(/  yearly, charges billed monthly: 0\/1/).to_stdout
      end
    end

    context "when serving is not open" do
      let(:serving_starts_at) { nil }

      it "reports the coverage since the ingestion started" do
        expect { invoke }.to output(a_string_including("Serving is not open", "Windows covered: 2/4 (50.0%)")).to_stdout
      end
    end

    context "when the organization is on the product events pipeline" do
      let(:organization) { create(:organization, clickhouse_events_store: true, feature_flags: %w[realtime_usage product_catalog]) }

      before { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = "product_events_raw" }
      after { ENV["LAGO_KAFKA_PRODUCT_RAW_EVENTS_TOPIC"] = nil }

      it "points at the contract comparison" do
        expect { invoke }.to raise_error(SystemExit).and output(/compare_contract_usage/).to_stderr.and output.to_stdout
      end
    end
  end
end
