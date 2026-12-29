# frozen_string_literal: true

require "rails_helper"

describe Clock::RefreshLifetimeUsagesJob, job: true do
  subject { described_class }

  describe ".perform" do
    let_it_be(:organization) { create_default(:organization) }

    let(:lifetime_usage1) { create(:lifetime_usage, organization:, recalculate_invoiced_usage: true) }
    let(:lifetime_usage2) { create(:lifetime_usage, organization:, recalculate_invoiced_usage: false) }

    before_all do
      create_default(:customer)
      create_default(:plan)
    end

    before do
      lifetime_usage1
      lifetime_usage2
    end

    context "when freemium" do
      it "does not call the refresh service" do
        described_class.perform_now
        expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(lifetime_usage1)
        expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(lifetime_usage2)
      end
    end

    context "when only premium", :premium do
      it "does not enqueue any job" do
        described_class.perform_now

        expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(lifetime_usage1)
        expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(lifetime_usage2)
      end
    end

    context "when premium & with the premium_integration enabled", :premium do
      let(:premium_integrations) { ["progressive_billing"] }
      let(:organization) { create(:organization, premium_integrations:) }
      let(:discarded_lifetime_usage) do
        create(:lifetime_usage, organization:, recalculate_invoiced_usage: true, deleted_at: Time.current)
      end
      let(:other_organization) { create(:organization) }
      let(:other_lifetime_usage) do
        create(:lifetime_usage, organization: other_organization, recalculate_invoiced_usage: true)
      end

      before do
        discarded_lifetime_usage
        other_lifetime_usage
      end

      it "enqueues a job for every usage that needs to be recalculated" do
        described_class.perform_now

        expect(LifetimeUsages::RecalculateAndCheckJob).to have_been_enqueued.with(lifetime_usage1).exactly(:once)
        expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(lifetime_usage2)
      end

      it "does not enqueue a job for a discarded lifetime usage" do
        described_class.perform_now

        expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(discarded_lifetime_usage)
      end

      it "does not enqueue a job for an organization without the integration" do
        described_class.perform_now

        expect(LifetimeUsages::RecalculateAndCheckJob).to have_been_enqueued.with(lifetime_usage1)
        expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(other_lifetime_usage)
      end

      context "with the lifetime_usage integration" do
        let(:premium_integrations) { ["lifetime_usage"] }

        it "enqueues a job for every usage that needs to be recalculated" do
          described_class.perform_now

          expect(LifetimeUsages::RecalculateAndCheckJob).to have_been_enqueued.with(lifetime_usage1).exactly(:once)
          expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(lifetime_usage2)
          expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(discarded_lifetime_usage)
          expect(LifetimeUsages::RecalculateAndCheckJob).not_to have_been_enqueued.with(other_lifetime_usage)
        end
      end

      context "with more flagged usages than a batch" do
        let(:more_lifetime_usages) do
          create_list(:lifetime_usage, 2, organization:, recalculate_invoiced_usage: true)
        end

        # A real batch holds 1000 rows, each needing its own subscription, so the job's
        # relation is extended to read batches of two: three flagged rows span two batches.
        let(:small_batches) do
          Module.new do
            def find_each(**options, &block)
              super(**options, batch_size: 2, &block)
            end
          end
        end

        before do
          more_lifetime_usages

          batches = small_batches
          allow(LifetimeUsage).to receive(:where).and_wrap_original do |original, *args, **kwargs|
            original.call(*args, **kwargs).extending(batches)
          end
        end

        it "enqueues a job for every flagged usage exactly once" do
          described_class.perform_now

          [lifetime_usage1, *more_lifetime_usages].each do |lifetime_usage|
            expect(LifetimeUsages::RecalculateAndCheckJob).to have_been_enqueued.with(lifetime_usage).exactly(:once)
          end
          expect(LifetimeUsages::RecalculateAndCheckJob).to have_been_enqueued.exactly(3).times
        end
      end
    end
  end

  describe "index usage", :premium, transaction: false do
    # Force PostgreSQL to use indexes even on a tiny test dataset so we can
    # verify the planner CAN use them for the query the job issues.
    # enable_sort is also disabled: the query orders by id, and without a sort
    # the planner must pick an index that provides that order for the
    # organization's flagged rows, instead of sorting the output of another one.
    around do |example|
      ActiveRecord::Base.connection.execute("SET enable_seqscan = off")
      ActiveRecord::Base.connection.execute("SET enable_sort = off")
      example.run
    ensure
      ActiveRecord::Base.connection.execute("SET enable_sort = on")
      ActiveRecord::Base.connection.execute("SET enable_seqscan = on")
    end

    let(:organization) { create(:organization, premium_integrations: ["progressive_billing"]) }

    before do
      create_list(:lifetime_usage, 5, organization:, recalculate_invoiced_usage: false)
      create(:lifetime_usage, organization:, recalculate_invoiced_usage: true)
      ActiveRecord::Base.connection.execute("ANALYZE lifetime_usages")
    end

    it "reads the flagged lifetime usages of an organization through the partial index" do
      queries = []
      collect = lambda do |*, payload|
        if payload[:sql].include?('FROM "lifetime_usages"') && payload[:sql].include?("recalculate_invoiced_usage")
          queries << payload
        end
      end
      ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { described_class.perform_now }

      expect(queries).not_to be_empty
      queries.each do |query|
        plan = ActiveRecord::Base.connection.exec_query("EXPLAIN #{query[:sql]}", "EXPLAIN", query[:binds])
        expect(plan.rows.flatten.join("\n")).to include("index_lifetime_usages_flagged_invoiced_by_organization")
      end
    end
  end
end
