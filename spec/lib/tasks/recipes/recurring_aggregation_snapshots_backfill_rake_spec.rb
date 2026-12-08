# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "recipes:recurring_aggregation_snapshots:backfill" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["recipes:recurring_aggregation_snapshots:backfill"] }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, organization:, customer:) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
  let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:) }
  let(:to_datetime) { Time.zone.parse("2026-09-30T23:59:59") }
  let(:subscription_ids) { "" }
  let(:dead_set) { [] }

  def stub_stdin(*responses)
    allow($stdin).to receive(:gets).and_return(*responses.map { "#{it}\n" })
  end

  def invoice_period(subscription)
    create(
      :invoice_subscription,
      subscription:,
      invoice: create(:invoice, organization:, customer:),
      invoicing_reason: :subscription_periodic,
      timestamp: to_datetime + 1.second,
      from_datetime: Time.zone.parse("2026-09-01"),
      to_datetime:,
      charges_from_datetime: Time.zone.parse("2026-09-01"),
      charges_to_datetime: to_datetime
    )
  end

  def job_entry(subscription, at: nil)
    instance_double(Sidekiq::SortedEntry, display_class: "RecurringAggregationSnapshots::BackfillJob",
      display_args: [subscription.to_global_id.to_s], at:)
  end

  before do
    Rake.application.rake_require("tasks/recipes/recurring_aggregation_snapshots_backfill")
    Rake::Task.define_task(:environment)
    task.reenable

    charge
    invoice_period(subscription)

    stub_stdin(organization.id, "y", subscription_ids, "y")
    allow(Sidekiq::Queue).to receive(:new).and_return([])
    allow(Sidekiq::ScheduledSet).to receive(:new).and_return([])
    allow(Sidekiq::Workers).to receive(:new).and_return([])
    allow(Sidekiq::DeadSet).to receive(:new).and_return(dead_set)
    allow(Kernel).to receive(:sleep)
  end

  it "enqueues a job per subscription of the organization and follows them until they ran" do
    expect { perform_enqueued_jobs { task.invoke } }.to output(
      a_string_including(
        "Warning: recurring_aggregation_snapshots is off",
        "1 active subscription(s) with a recurring sum charge and an invoiced period.",
        "Enqueued 1 job(s). Stopping this task leaves them running.",
        "  1/1 job(s) ran, 0 pending",
        "Subscriptions backfilled: 1/1, failed: 0, not enqueued: 0, nothing written: 0"
      )
    ).to_stdout

    expect(RecurringAggregationSnapshot.where(subscription:).sole).to have_attributes(charge_id: charge.id, units: 0)
  end

  context "with listed subscriptions" do
    let(:other_subscription) { create(:subscription, organization:, customer:, plan: subscription.plan) }
    let(:terminated_subscription) { create(:subscription, :terminated, organization:, customer:) }
    let(:subscription_ids) { "#{subscription.id},#{terminated_subscription.id}" }

    before { invoice_period(other_subscription) }

    it "backfills those it can only" do
      expect { perform_enqueued_jobs { task.invoke } }.to output(
        a_string_including(
          "Skipped, not found or without a recurring sum charge or an invoiced period:\n#{terminated_subscription.id}\n",
          "Subscriptions backfilled: 1/1, failed: 0, not enqueued: 0, nothing written: 0"
        )
      ).to_stdout

      expect(RecurringAggregationSnapshot.distinct.pluck(:subscription_id)).to eq([subscription.id])
    end
  end

  context "with the snapshot writes on" do
    let(:organization) { create(:organization, feature_flags: ["recurring_aggregation_snapshots"]) }

    it "does not warn" do
      expect { perform_enqueued_jobs { task.invoke } }.not_to output(/Warning/).to_stdout
    end

    context "with the skip_recurring_aggregation_snapshots feature flag" do
      let(:organization) do
        create(:organization, feature_flags: %w[recurring_aggregation_snapshots skip_recurring_aggregation_snapshots])
      end

      it "warns that no invoice will write the snapshots, and still writes them" do
        expect { perform_enqueued_jobs { task.invoke } }
          .to output(/Warning: recurring_aggregation_snapshots is off or skip_recurring_aggregation_snapshots is on/).to_stdout

        expect(RecurringAggregationSnapshot.where(subscription:).sole).to have_attributes(charge_id: charge.id, units: 0)
      end
    end
  end

  context "when a job died" do
    let(:dead_set) { [job_entry(subscription, at: 1.minute.from_now), job_entry(create(:subscription, organization:), at: 1.day.ago)] }

    it "lists the subscriptions to rerun" do
      expect { task.invoke }.to output(
        a_string_including(
          "Subscriptions backfilled: 0/1, failed: 1, not enqueued: 0, nothing written: 0",
          "Failed, rerun them by listing them:\n#{subscription.id}\n"
        )
      ).to_stdout
    end
  end

  context "when a job writes nothing" do
    it "lists the subscription apart from the failed ones" do
      expect { task.invoke }.to output(
        a_string_including(
          "Subscriptions backfilled: 0/1, failed: 0, not enqueued: 0, nothing written: 1",
          "Nothing written, no snapshot to store (see Fees::ChargeService):\n#{subscription.id}\n"
        )
      ).to_stdout
    end
  end

  context "with jobs still pending" do
    let(:other_organization_subscription) { create(:subscription) }

    before do
      allow(Sidekiq::Workers).to receive(:new).and_return(
        [["process", "thread", instance_double(Sidekiq::Work, job: job_entry(subscription))]],
        [["process", "thread", instance_double(Sidekiq::Work, job: job_entry(other_organization_subscription))]]
      )
    end

    it "polls until two polls find none of its jobs pending" do
      expect { perform_enqueued_jobs { task.invoke } }.to output(
        a_string_including("  0/1 job(s) ran, 1 pending\n  1/1 job(s) ran, 0 pending\n  1/1 job(s) ran, 0 pending\n\n")
      ).to_stdout
    end
  end

  context "without subscription to backfill" do
    before { RecurringAggregationSnapshots::BackfillService.invoiced_periods.delete_all }

    it "aborts" do
      expect { task.invoke }.to raise_error(SystemExit).and output(/0 active subscription/).to_stdout
    end
  end

  context "with backfillable contracts" do
    let(:organization) { create(:organization, feature_flags: ["recurring_aggregation_snapshots"]) }
    let(:contract) { create(:contract, organization:, customer:) }
    let(:contract_ids) { "" }

    before do
      product = create(:product, :metered, organization:, billable_metric:)
      contract_rate_card = create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, product:))
      create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_metered_arrears", processed_at: Time.current)

      # Written by the job: its watermark follows the start of the task
      create(:contract_recurring_aggregation_snapshot, organization:, contract:, product:, watermark: 1.hour.from_now)

      stub_stdin(organization.id, "y", subscription_ids, contract_ids, "y")
      allow(RecurringAggregationSnapshots::ContractBackfillService).to receive(:call).and_return(
        RecurringAggregationSnapshots::ContractBackfillService::Result.new.tap { it.failed_rate_cards = [] }
      )
    end

    it "enqueues a job per contract as well and reports them apart" do
      expect { perform_enqueued_jobs { task.invoke } }.to output(
        a_string_including(
          "blank fills the whole organization unless contract IDs are listed next; none skips subscriptions",
          "1 active contract(s) with a recurring sum rate card and a closed period.",
          "Enqueued 2 job(s).",
          "Subscriptions backfilled: 1/1, failed: 0, not enqueued: 0, nothing written: 0",
          "Contracts backfilled: 1/1, failed: 0, not enqueued: 0, nothing written: 0"
        )
      ).to_stdout

      expect(RecurringAggregationSnapshots::ContractBackfillService).to have_received(:call).with(contract:)
    end

    context "with a second card that wrote nothing" do
      before do
        product = create(:product, :metered, organization:, billable_metric: create(:sum_billable_metric, organization:, recurring: true))
        contract_rate_card = create(:contract_rate_card, organization:, contract:, rate_card: create(:rate_card, organization:, product:))
        create(:billing_operation, organization:, customer:, contract_rate_card:, action_type: "close_metered_arrears", processed_at: Time.current)
      end

      it "does not count the contract as backfilled" do
        expect { perform_enqueued_jobs { task.invoke } }.to output(
          a_string_including(
            "Contracts backfilled: 0/1, failed: 0, not enqueued: 0, nothing written: 1",
            "Not every card written, no snapshot to store for some (see Fees::ChargeService):\n#{contract.id}\n"
          )
        ).to_stdout
      end
    end

    context "with listed contracts" do
      let(:contract_ids) { "#{contract.id},#{SecureRandom.uuid}" }

      it "backfills those it can, and no subscription" do
        expect { perform_enqueued_jobs { task.invoke } }.to output(
          a_string_including(
            "Skipped, not found or without a recurring sum rate card or a closed period:\n",
            "0 active subscription(s)",
            "Enqueued 1 job(s)."
          )
        ).to_stdout

        expect(RecurringAggregationSnapshot.where(subscription:)).to be_empty
      end
    end

    context "when subscriptions are skipped" do
      let(:subscription_ids) { "none" }

      it "backfills every contract and no subscription" do
        expect { perform_enqueued_jobs { task.invoke } }.to output(
          a_string_including("0 active subscription(s)", "Enqueued 1 job(s).")
        ).to_stdout

        expect(RecurringAggregationSnapshots::ContractBackfillService).to have_received(:call).with(contract:)
        expect(RecurringAggregationSnapshot.where(subscription:)).to be_empty
      end
    end

    context "when contracts are skipped" do
      let(:contract_ids) { "none" }

      it "backfills every subscription and no contract" do
        expect { perform_enqueued_jobs { task.invoke } }.to output(a_string_including("Enqueued 1 job(s).")).to_stdout

        expect(RecurringAggregationSnapshots::ContractBackfillService).not_to have_received(:call)
      end
    end

    context "with listed subscriptions only" do
      let(:subscription_ids) { subscription.id }

      it "leaves the contracts out" do
        expect { perform_enqueued_jobs { task.invoke } }.to output(a_string_including("Enqueued 1 job(s).")).to_stdout

        expect(RecurringAggregationSnapshots::ContractBackfillService).not_to have_received(:call)
      end
    end
  end
end
