# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "recipes:clickhouse:enable_clickhouse_events_store", clickhouse: true do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["recipes:clickhouse:enable_clickhouse_events_store"] }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, customer:, organization:) }
  let(:timestamp) { Time.current.beginning_of_hour - 1.hour }

  # An abort the example does not expect would stop the whole RSpec run instead of failing one example
  around do |example|
    example.run
  rescue SystemExit => e
    raise "Unexpected abort: #{e.message}"
  end

  before do
    Rake.application.rake_require("tasks/recipes/clickhouse")
    Rake::Task.define_task(:environment)
    task.reenable

    ::Clickhouse::EventsEnriched.connection.execute("TRUNCATE TABLE events_enriched")
  end

  def stub_stdin(*responses)
    allow($stdin).to receive(:gets).and_return(*responses.map { |r| "#{r}\n" })
  end

  def stub_usage(*amount_cents_per_call)
    stub = allow(Invoices::CustomerUsageService).to receive(:call)
    return if amount_cents_per_call.empty?

    results = amount_cents_per_call.map do |cents|
      fees = cents.nil? ? [] : [Fee.new(amount_cents: cents)]
      BaseResult[:usage].new.tap { |r| r.usage = SubscriptionUsage.new(fees:) }
    end
    stub.and_return(*results)
  end

  context "when organization is not found" do
    before { stub_stdin("00000000") }

    it "aborts" do
      expect { task.invoke }.to raise_error(SystemExit)
    end
  end

  context "when organization already uses ClickHouse events store" do
    let(:organization) { create(:organization, clickhouse_events_store: true) }

    before { stub_stdin(organization.id, "y") }

    it "aborts" do
      expect { task.invoke }.to raise_error(SystemExit)
    end
  end

  context "when Postgres and ClickHouse counts do not match" do
    before do
      create(:event,
        organization_id: organization.id,
        subscription:,
        external_subscription_id: subscription.external_id,
        timestamp:)

      stub_stdin(organization.id, "y", "")
    end

    it "aborts" do
      expect { task.invoke }.to raise_error(SystemExit)
      expect(organization.reload.clickhouse_events_store).to be(false)
    end
  end

  context "when ClickHouse has events with enrichment issues" do
    before do
      create(:event,
        organization_id: organization.id,
        subscription:,
        external_subscription_id: subscription.external_id,
        timestamp:)

      create(:clickhouse_events_enriched,
        organization_id: organization.id,
        external_subscription_id: subscription.external_id,
        timestamp:,
        value: "<nil>")

      stub_stdin(organization.id, "y", "")
    end

    it "aborts" do
      expect { task.invoke }.to raise_error(SystemExit)
      expect(organization.reload.clickhouse_events_store).to be(false)
    end
  end

  context "when counts match and no enrichment issues" do
    before do
      allow(ApiKeys::CacheService).to receive(:expire_all_cache)
      stub_usage(1000, 1000)

      create(:event,
        organization_id: organization.id,
        subscription:,
        external_subscription_id: subscription.external_id,
        timestamp:)

      create(:clickhouse_events_enriched,
        organization_id: organization.id,
        external_subscription_id: subscription.external_id,
        timestamp:)
    end

    context "when user confirms" do
      before { stub_stdin(organization.id, "y", "", "y") }

      it "enables ClickHouse events store and expires the API key cache" do
        task.invoke

        organization.reload
        expect(organization.clickhouse_events_store).to be(true)
        expect(ApiKeys::CacheService).to have_received(:expire_all_cache).with(organization)
      end

      context "with recurring aggregation snapshots" do
        let(:charge) { create(:standard_charge, organization:) }
        let(:snapshot) { create(:recurring_aggregation_snapshot, charge:) }
        let(:other_snapshot) { create(:recurring_aggregation_snapshot) }

        before do
          snapshot
          other_snapshot
        end

        it "deletes the organization's snapshots only" do
          task.invoke

          expect(RecurringAggregationSnapshot.where(organization:)).to be_empty
          expect(RecurringAggregationSnapshot.all).to eq([other_snapshot])
        end
      end

      context "with contract recurring aggregation snapshots" do
        let(:contract_snapshot) { create(:contract_recurring_aggregation_snapshot, organization:) }
        let(:other_contract_snapshot) { create(:contract_recurring_aggregation_snapshot, organization: create(:organization)) }

        before do
          contract_snapshot
          other_contract_snapshot
        end

        it "deletes the organization's contract snapshots only" do
          task.invoke

          expect(ContractRecurringAggregationSnapshot.all).to eq([other_contract_snapshot])
        end
      end
    end

    context "when a job started before the switch writes a snapshot after it" do
      let(:charge) { create(:standard_charge, organization:) }
      let(:snapshots_enabled_before_second_deletion) { [] }

      before do
        charge
        answers = [organization.id, "y", "", "y"]

        allow($stdin).to receive(:gets) do
          next "#{answers.shift}\n" if answers.any?

          create(:recurring_aggregation_snapshot, charge:)
          snapshots_enabled_before_second_deletion << RecurringAggregationSnapshots.enabled?(Organization.find(organization.id))
          "#{second_deletion_answer}\n"
        end
      end

      context "when user confirms the second deletion" do
        let(:second_deletion_answer) { "y" }

        it "keeps snapshots off until the second deletion, then deletes the late snapshot and turns them back on" do
          task.invoke

          organization.reload
          expect(snapshots_enabled_before_second_deletion).to eq([false])
          expect(organization.clickhouse_events_store).to be(true)
          expect(RecurringAggregationSnapshot.where(organization:)).to be_empty
          expect(RecurringAggregationSnapshots.enabled?(organization)).to be(true)
        end

        context "when the organization was already opted out" do
          let(:organization) { create(:organization, feature_flags: ["skip_recurring_aggregation_snapshots"]) }

          it "keeps it opted out" do
            task.invoke

            expect(RecurringAggregationSnapshots.enabled?(organization.reload)).to be(false)
          end
        end
      end

      context "when the organization's flags change while the task runs" do
        let(:second_deletion_answer) { "y" }
        let(:flag_set_before_switch) { "persisted_recurring_values" }

        before do
          answers = [organization.id, "y", ""]

          allow($stdin).to receive(:gets) do
            next "#{answers.shift}\n" if answers.any?

            if Organization.find(organization.id).clickhouse_events_store?
              Organization.find(organization.id).enable_feature_flag!(:recurring_aggregation_snapshots)
              next "#{second_deletion_answer}\n"
            end

            Organization.find(organization.id).enable_feature_flag!(flag_set_before_switch)
            "y\n"
          end
        end

        it "keeps the flags set by others" do
          task.invoke

          expect(organization.reload.feature_flags).to match_array(%w[persisted_recurring_values recurring_aggregation_snapshots])
        end

        context "when the opt-out is set before the switch" do
          let(:flag_set_before_switch) { "skip_recurring_aggregation_snapshots" }

          it "keeps it opted out" do
            task.invoke

            expect(organization.reload.feature_flags).to match_array(%w[skip_recurring_aggregation_snapshots recurring_aggregation_snapshots])
          end
        end
      end

      context "when user declines the second deletion" do
        let(:second_deletion_answer) { "n" }

        it "keeps the late snapshot, the store switch and the opt-out" do
          task.invoke

          organization.reload
          expect(organization.clickhouse_events_store).to be(true)
          expect(RecurringAggregationSnapshot.where(organization:).count).to eq(1)
          expect(RecurringAggregationSnapshots.enabled?(organization)).to be(false)
        end
      end
    end

    context "when user declines the final confirmation" do
      let(:snapshot) { create(:recurring_aggregation_snapshot, charge: create(:standard_charge, organization:)) }

      before do
        snapshot
        stub_stdin(organization.id, "y", "", "n")
      end

      it "aborts without updating the organization or its snapshots" do
        expect { task.invoke }.to raise_error(SystemExit)
        expect(organization.reload.clickhouse_events_store).to be(false)
        expect(RecurringAggregationSnapshot.all).to eq([snapshot])
      end
    end
  end

  context "when ClickHouse has duplicate rows for the same logical event" do
    let(:transaction_id) { "tr_#{SecureRandom.hex}" }
    let(:code) { "event_code" }

    before do
      allow(ApiKeys::CacheService).to receive(:expire_all_cache)
      stub_usage(1000, 1000)

      create(:event,
        organization_id: organization.id,
        subscription:,
        external_subscription_id: subscription.external_id,
        transaction_id:,
        code:,
        timestamp:)

      2.times do
        create(:clickhouse_events_enriched,
          organization_id: organization.id,
          external_subscription_id: subscription.external_id,
          transaction_id:,
          code:,
          timestamp:)
      end

      stub_stdin(organization.id, "y", "", "y")
    end

    it "deduplicates ClickHouse rows and enables the store" do
      task.invoke

      expect(organization.reload.clickhouse_events_store).to be(true)
    end
  end

  context "with usage comparison step" do
    before do
      allow(ApiKeys::CacheService).to receive(:expire_all_cache)

      create(:event,
        organization_id: organization.id,
        subscription:,
        external_subscription_id: subscription.external_id,
        timestamp:)

      create(:clickhouse_events_enriched,
        organization_id: organization.id,
        external_subscription_id: subscription.external_id,
        timestamp:)
    end

    context "when PG and CH usage totals match" do
      let(:snapshot_reads) { [] }

      before do
        allow(Invoices::CustomerUsageService).to receive(:call) do
          snapshot_reads << RecurringAggregationSnapshots.read_enabled?(organization)
          BaseResult[:usage].new.tap { |r| r.usage = SubscriptionUsage.new(fees: [Fee.new(amount_cents: 1000)]) }
        end
        stub_stdin(organization.id, "y", "", "y", "y")
      end

      it "compares both stores without reading the Postgres snapshots" do
        task.invoke

        expect(organization.reload.clickhouse_events_store).to be(true)
        expect(snapshot_reads).to eq([false, false])
        expect(RecurringAggregationSnapshots.read_enabled?(organization)).to be(true)
      end
    end

    context "when PG and CH usage totals diverge and no recent events were received" do
      before do
        stub_usage(1000, 1200)
        stub_stdin(organization.id, "y", "")
      end

      it "aborts" do
        expect { task.invoke }.to raise_error(SystemExit)
        expect(organization.reload.clickhouse_events_store).to be(false)
      end
    end

    context "when PG and CH usage totals diverge but events were received in the last minute" do
      before do
        # The task counts events up to the start of the hour: the recent one must be after it
        travel_to(Time.current.beginning_of_hour + 30.minutes)
        create(:event,
          organization_id: organization.id,
          subscription:,
          external_subscription_id: subscription.external_id,
          timestamp: 10.seconds.ago)

        allow(Kernel).to receive(:sleep) # rubocop:disable  RSpec/AnyInstance
      end

      context "when the retry resolves the difference" do
        before do
          stub_usage(1000, 1200, 1000, 1000)
          stub_stdin(organization.id, "y", "", "y")
        end

        it "retries and proceeds to enable the store" do
          task.invoke

          expect(organization.reload.clickhouse_events_store).to be(true)
          expect(Invoices::CustomerUsageService).to have_received(:call).exactly(4).times
        end
      end

      context "when the retry still shows a difference" do
        before do
          stub_usage(1000, 1200, 1000, 1300)
          stub_stdin(organization.id, "y", "")
        end

        it "aborts" do
          expect { task.invoke }.to raise_error(SystemExit)
          expect(organization.reload.clickhouse_events_store).to be(false)
        end
      end
    end

    context "when no active subscription matches the top external_ids" do
      let(:subscription) { create(:subscription, :canceled, customer:, organization:) }

      before do
        stub_usage  # never called
        stub_stdin(organization.id, "y", "", "y")
      end

      it "skips the comparison and proceeds" do
        task.invoke

        expect(organization.reload.clickhouse_events_store).to be(true)
        expect(Invoices::CustomerUsageService).not_to have_received(:call)
      end
    end
  end
end
