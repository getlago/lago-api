# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "recipes:recurring_aggregation_snapshots:compare_usage" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["recipes:recurring_aggregation_snapshots:compare_usage"] }

  let(:organization) { create(:organization) }
  let(:subscription) { create(:subscription, organization:, customer: create(:customer, organization:)) }
  let(:billable_metric) { create(:sum_billable_metric, organization:, recurring: true) }
  let(:charge) { create(:standard_charge, plan: subscription.plan, billable_metric:) }
  let(:csv_path) { Rails.root.join("tmp", "recurring_snapshots_comparison_spec_#{SecureRandom.hex(4)}.csv").to_s }

  let(:comparison) { comparison_result(rows: [row]) }
  let(:row) { build_row(snapshot_units: BigDecimal(10)) }
  let(:pay_in_advance_csv_path) { csv_path.sub(/\.csv\z/, "_pay_in_advance.csv") }
  let(:pay_in_advance_comparison) { pay_in_advance_result(rows: [pay_in_advance_row]) }
  let(:pay_in_advance_row) { build_pay_in_advance_row(snapshot_aggregation: BigDecimal(10)) }

  def build_pay_in_advance_row(snapshot_aggregation:, snapshot_read: true)
    aggregation = RecurringAggregationSnapshots::ComparePayInAdvanceService::Aggregation
    values = {count: 4, pay_in_advance_aggregation: BigDecimal(2), full_units_number: nil, current_aggregation: nil,
              max_aggregation: nil, max_aggregation_with_proration: nil, units_applied: nil}

    RecurringAggregationSnapshots::ComparePayInAdvanceService::Row.new(
      event_transaction_id: "tr_1",
      event_timestamp: Time.zone.parse("2022-05-10"),
      charge_id: charge.id,
      billable_metric_code: billable_metric.code,
      charge_filter_id: nil,
      grouped_by: {},
      snapshot_read:,
      snapshot: aggregation.new(aggregation: snapshot_aggregation, **values),
      full_scan: aggregation.new(aggregation: BigDecimal(10), **values)
    )
  end

  def pay_in_advance_result(rows:, compared_charges_count: 1)
    RecurringAggregationSnapshots::ComparePayInAdvanceService::Result.new.tap do
      it.rows = rows
      it.differences = rows.select(&:different?)
      it.compared_charges_count = compared_charges_count
      it.compared_events_count = rows.size
      it.rechecked = false
    end
  end

  def build_row(snapshot_units:, item_id: charge.id)
    totals = RecurringAggregationSnapshots::UsageComparison::Totals
    RecurringAggregationSnapshots::UsageComparison::Row.new(
      item_id:,
      billable_metric_code: billable_metric.code,
      filter_id: nil,
      grouped_by: {},
      snapshot_read: true,
      snapshot: totals.new(
        units: snapshot_units, total_aggregated_units: snapshot_units, amount_cents: 1000, events_count: 4,
        presentation_breakdowns: {{"region" => "eu"} => snapshot_units}
      ),
      full_scan: totals.new(
        units: BigDecimal(10), total_aggregated_units: BigDecimal(10), amount_cents: 1000, events_count: 4,
        presentation_breakdowns: {{"region" => "eu"} => BigDecimal(10)}
      )
    )
  end

  def comparison_result(rows:, snapshot_items_count: 1, result_class: RecurringAggregationSnapshots::CompareUsageService::Result)
    result_class.new.tap do
      it.rows = rows
      it.differences = rows.select(&:different?)
      it.compared_items_count = 1
      it.snapshot_items_count = snapshot_items_count
      it.rechecked = false
    end
  end

  def stub_stdin(*responses)
    allow($stdin).to receive(:gets).and_return(*responses.map { "#{it}\n" })
  end

  def create_invoiced_period(subscription)
    create(:invoice_subscription, :boundaries, subscription:, invoice: create(:invoice, organization: subscription.organization), invoicing_reason: :subscription_periodic)
  end

  before do
    Rake.application.rake_require("tasks/recipes/recurring_aggregation_snapshots")
    Rake::Task.define_task(:environment)
    task.reenable

    allow(RecurringAggregationSnapshots::CompareUsageService).to receive(:call).and_return(comparison)
    allow(RecurringAggregationSnapshots::ComparePayInAdvanceService).to receive(:call).and_return(pay_in_advance_comparison)
  end

  after { FileUtils.rm_f([csv_path, pay_in_advance_csv_path]) }

  it "lists the aggregation fields the pay in advance comparison compares" do
    expect(RECURRING_SNAPSHOTS_PAY_IN_ADVANCE_AGGREGATION_FIELDS)
      .to eq(RecurringAggregationSnapshots::ComparePayInAdvanceService::Aggregation.members)
  end

  context "with listed subscriptions" do
    before { stub_stdin(organization.id, "y", subscription.id, csv_path) }

    it "compares the given subscription and writes one CSV row per leaf" do
      expect { task.invoke }.to output(/No mismatch over the items and events read from a snapshot/).to_stdout

      expect(RecurringAggregationSnapshots::CompareUsageService).to have_received(:call).with(subscription:)

      csv = CSV.read(csv_path)
      expect(csv.first).to eq(RECURRING_SNAPSHOTS_CSV_HEADERS)
      expect(csv.second).to eq(
        [
          "subscription",
          subscription.id,
          subscription.external_id,
          charge.id,
          billable_metric.code,
          nil,
          "{}",
          "true",
          "10.0",
          "10.0",
          "10.0",
          "10.0",
          "1000",
          "1000",
          "4",
          "4",
          [{groups: {region: "eu"}, units: "10.0"}].to_json,
          [{groups: {region: "eu"}, units: "10.0"}].to_json
        ]
      )

      pay_in_advance_csv = CSV.read(pay_in_advance_csv_path)
      expect(pay_in_advance_csv.first).to eq(RECURRING_SNAPSHOTS_PAY_IN_ADVANCE_CSV_HEADERS)
      expect(pay_in_advance_csv.second).to eq(
        [
          subscription.id,
          subscription.external_id,
          "tr_1",
          "2022-05-10T00:00:00.000Z",
          charge.id,
          billable_metric.code,
          nil,
          "{}",
          "true",
          "10.0", "10.0",
          "4", "4",
          "2.0", "2.0",
          nil, nil,
          nil, nil,
          nil, nil,
          nil, nil,
          nil, nil
        ]
      )
    end

    context "when a pay in advance event mismatches" do
      let(:pay_in_advance_row) { build_pay_in_advance_row(snapshot_aggregation: BigDecimal(12)) }

      it "reports the mismatch" do
        expect { task.invoke }.to output(
          a_string_including("1 mismatching event bucket(s)", "Mismatches detected, investigate before enabling the organization")
        ).to_stdout
      end
    end

    context "when no pay in advance bucket read a snapshot" do
      let(:pay_in_advance_row) { build_pay_in_advance_row(snapshot_aggregation: BigDecimal(10), snapshot_read: false) }

      it "says the run proves nothing about pay in advance parity" do
        expect { task.invoke }.to output(
          a_string_including(
            "pay in advance buckets read from a snapshot: 0",
            "no pay in advance bucket read one: this run says nothing about pay in advance parity"
          )
        ).to_stdout
      end
    end

    context "when no pay in advance event was replayed" do
      let(:pay_in_advance_comparison) { pay_in_advance_result(rows: []) }

      it "says the run proves nothing about pay in advance parity" do
        expect { task.invoke }.to output(
          a_string_including(
            "pay in advance events replayed: 0",
            "no pay in advance bucket read one: this run says nothing about pay in advance parity"
          )
        ).to_stdout
      end

      context "without a pay in advance charge" do
        let(:pay_in_advance_comparison) { pay_in_advance_result(rows: [], compared_charges_count: 0) }

        it "reports no mismatch" do
          expect { task.invoke }.to output(/No mismatch over the items and events read from a snapshot/).to_stdout
        end
      end
    end

    context "when a leaf mismatches" do
      let(:row) { build_row(snapshot_units: BigDecimal(12)) }

      it "reports the mismatch" do
        expect { task.invoke }.to output(/Mismatches detected, investigate before enabling the organization/).to_stdout
      end
    end

    context "when no subscription read a snapshot" do
      let(:comparison) { comparison_result(rows: [], snapshot_items_count: 0) }
      let(:pay_in_advance_comparison) { pay_in_advance_result(rows: []) }

      it "says the run proves nothing about parity" do
        expect { task.invoke }.to output(/this run says nothing about parity/).to_stdout
      end
    end
  end

  context "when every comparison fails" do
    before do
      allow(RecurringAggregationSnapshots::CompareUsageService).to receive(:call)
        .and_return(BaseService::Result.new.service_failure!(code: "boom", message: "boom"))
      stub_stdin(organization.id, "y", subscription.id, csv_path)
    end

    it "says nothing could be compared" do
      expect { task.invoke }.to output(/Nothing could be compared/).to_stdout
    end
  end

  context "when one comparison fails and the others match" do
    let(:other_subscription) { create(:subscription, organization:, customer: subscription.customer) }

    before do
      allow(RecurringAggregationSnapshots::CompareUsageService).to receive(:call)
        .with(subscription: other_subscription)
        .and_return(BaseService::Result.new.service_failure!(code: "boom", message: "boom"))
      stub_stdin(organization.id, "y", "#{subscription.id} #{other_subscription.id}", csv_path)
    end

    it "says the run is inconclusive" do
      expect { task.invoke }.to output(/No mismatch over the comparisons that ran, but 1 failed/).to_stdout
    end
  end

  context "when only the pay in advance comparison fails" do
    let(:pay_in_advance_comparison) { BaseService::Result.new.service_failure!(code: "boom", message: "boom") }

    before { stub_stdin(organization.id, "y", subscription.id, csv_path) }

    it "keeps the current usage comparison" do
      expect { task.invoke }.to output(
        a_string_including(
          "pay in advance: FAILED",
          "compared:                       1 (0 failed)",
          "pay in advance events replayed: 0 (1 failed)",
          "No mismatch over the comparisons that ran, but 1 failed: rerun them before enabling the organization."
        )
      ).to_stdout
      expect(CSV.read(csv_path).size).to eq(2)
    end

    context "when a leaf mismatches" do
      let(:row) { build_row(snapshot_units: BigDecimal(12)) }

      it "reports the mismatch" do
        expect { task.invoke }.to output(/Mismatches detected, investigate before enabling the organization/).to_stdout
      end
    end

    context "when current usage read no snapshot" do
      let(:comparison) { comparison_result(rows: [], snapshot_items_count: 0) }

      it "asks to rerun the failed comparison instead of reporting no snapshot" do
        expect { task.invoke }.to output(
          a_string_including(
            "without snapshot:               0",
            "No mismatch over the comparisons that ran, but 1 failed: rerun them before enabling the organization."
          )
        ).to_stdout
      end
    end
  end

  context "with contract snapshots" do
    let(:contract) { create(:contract, organization:, customer: subscription.customer) }
    let(:product) { create(:product, organization:, billable_metric:) }
    let(:contract_comparison) do
      comparison_result(
        rows: [build_row(snapshot_units: BigDecimal(10), item_id: product.id)],
        result_class: RecurringAggregationSnapshots::CompareContractUsageService::Result
      )
    end
    let(:other_organization_contract) do
      other_organization = create(:organization)
      create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization)).tap do
        create(:contract_recurring_aggregation_snapshot, organization: other_organization, contract: it)
      end
    end

    before do
      create(:contract_recurring_aggregation_snapshot, organization:, contract:, product:)
      allow(RecurringAggregationSnapshots::CompareContractUsageService).to receive(:call).and_return(contract_comparison)
    end

    context "with a listed contract" do
      before { stub_stdin(organization.id, "y", subscription.id, contract.id, csv_path) }

      it "compares the contract usage after the subscriptions, in the same CSV, and no contract pay in advance" do
        expect { task.invoke }.to output(
          a_string_including(
            "Contract IDs to compare (comma or space separated; blank samples the organization unless " \
            "subscription IDs were listed; none skips contracts): ",
            "Contract #{contract.id} (#{contract.external_id}): 1/1 products read from a snapshot"
          )
        ).to_stdout

        expect(RecurringAggregationSnapshots::CompareContractUsageService).to have_received(:call).with(contract:)
        expect(RecurringAggregationSnapshots::ComparePayInAdvanceService).to have_received(:call).once.with(subscription:)
        expect(CSV.read(csv_path).map(&:first)).to eq(["owner_type", "subscription", "contract"])
        expect(CSV.read(csv_path).last.first(6)).to eq(["contract", contract.id, contract.external_id, product.id, billable_metric.code, nil])
        expect(CSV.read(pay_in_advance_csv_path).drop(1).map(&:first)).to eq([subscription.id])
      end
    end

    context "with an unknown listed contract" do
      before { stub_stdin(organization.id, "y", subscription.id, "#{contract.id} #{other_organization_contract.id}", csv_path) }

      it "names the skipped id, a contract of another organization included" do
        expect { task.invoke }.to output(
          /Not found among the organization's active contract\(s\) with snapshots, skipped: #{other_organization_contract.id}/
        ).to_stdout
        expect(RecurringAggregationSnapshots::CompareContractUsageService).to have_received(:call).once.with(contract:)
      end
    end

    context "without any subscription to compare" do
      before do
        subscription
        # Nothing listed: no subscription to sample, then 5 contracts
        stub_stdin(organization.id, "y", "", "", "5", csv_path)
      end

      it "compares the sampled contract instead of aborting" do
        expect { task.invoke }.to output(
          a_string_including("0 of them have a recurring charge and an invoiced period", "Comparing 0 subscription(s)")
        ).to_stdout
        expect(RecurringAggregationSnapshots::CompareContractUsageService).to have_received(:call).with(contract:)
      end
    end

    context "with listed subscriptions only" do
      before { stub_stdin(organization.id, "y", subscription.id, "", csv_path) }

      it "leaves the contracts out" do
        expect { task.invoke }.to output(/Comparing 1 subscription\(s\)/).to_stdout
        expect(RecurringAggregationSnapshots::CompareContractUsageService).not_to have_received(:call)
      end
    end

    context "when subscriptions are skipped" do
      before { stub_stdin(organization.id, "y", "none", "", "5", csv_path) }

      it "samples the contracts only" do
        expect { task.invoke }.to output(a_string_including("Comparing 0 subscription(s)", "Comparing 1 contract(s)")).to_stdout
        expect(RecurringAggregationSnapshots::CompareUsageService).not_to have_received(:call)
        expect(RecurringAggregationSnapshots::CompareContractUsageService).to have_received(:call).with(contract:)
      end
    end

    context "when contracts are skipped" do
      before do
        create_invoiced_period(subscription)
        stub_stdin(organization.id, "y", "", "none", "5", csv_path)
      end

      it "samples the subscriptions only" do
        expect { task.invoke }.to output(/Comparing 1 subscription\(s\)/).to_stdout
        expect(RecurringAggregationSnapshots::CompareContractUsageService).not_to have_received(:call)
      end
    end

    context "with nothing listed" do
      before do
        create_invoiced_period(subscription)
        # Subscription IDs, contract IDs, then the subscription and the contract sample sizes
        stub_stdin(organization.id, "y", "", "", "5", "5", csv_path)
      end

      it "samples both" do
        expect { task.invoke }.to output(
          a_string_including("Comparing 1 subscription(s)", "Organization has 1 active contract(s) with snapshots.", "Comparing 1 contract(s)")
        ).to_stdout
        expect(RecurringAggregationSnapshots::CompareUsageService).to have_received(:call).with(subscription:)
        expect(RecurringAggregationSnapshots::CompareContractUsageService).to have_received(:call).with(contract:)
      end
    end

    context "without listed contracts" do
      before do
        create(:contract, organization:, customer: subscription.customer)
        terminated = create(:contract, organization:, customer: subscription.customer, status: :terminated)
        create(:contract_recurring_aggregation_snapshot, organization:, contract: terminated, product:)
        other_organization_contract
        stub_stdin(organization.id, "y", "", "", "5", csv_path)
      end

      it "samples the active contracts with snapshots" do
        expect { task.invoke }.to output(/Organization has 1 active contract\(s\) with snapshots/).to_stdout
        expect(RecurringAggregationSnapshots::CompareContractUsageService).to have_received(:call).once.with(contract:)
      end
    end
  end

  context "without contract snapshots" do
    before { stub_stdin(organization.id, "y", subscription.id, csv_path) }

    it "asks for the subscriptions to compare only" do
      expect { task.invoke }.to output(
        a_string_including("Subscription IDs to compare (comma or space separated, leave blank to sample the organization): ")
      ).to_stdout
    end
  end

  context "with an unknown listed subscription" do
    before { stub_stdin(organization.id, "y", "#{subscription.id} #{SecureRandom.uuid}", csv_path) }

    it "names the skipped id" do
      expect { task.invoke }.to output(/Not found in the organization, skipped/).to_stdout
      expect(RecurringAggregationSnapshots::CompareUsageService).to have_received(:call).once
    end
  end

  context "with a listed subscription without snapshot" do
    let(:other_subscription) { create(:subscription, organization:, customer: subscription.customer) }

    before { stub_stdin(organization.id, "y", other_subscription.id, csv_path) }

    it "compares it" do
      expect { task.invoke }.to output(/Comparing 1 subscription\(s\)/).to_stdout

      expect(RecurringAggregationSnapshots::CompareUsageService).to have_received(:call).once
      expect(RecurringAggregationSnapshots::CompareUsageService).to have_received(:call).with(subscription: other_subscription)
    end
  end

  context "when no active subscription of the organization has a recurring charge and an invoiced period" do
    before do
      subscription
      stub_stdin(organization.id, "y", "", "abc")
    end

    it "aborts before asking for a sample size" do
      expect { task.invoke }.to raise_error(SystemExit, "No subscription or contract to compare.")
        .and output(/0 of them have a recurring charge and an invoiced period/).to_stdout
    end
  end

  context "with an invalid sample size" do
    before do
      create_invoiced_period(subscription)
      stub_stdin(organization.id, "y", "", "abc")
    end

    it "aborts" do
      expect { task.invoke }.to raise_error(SystemExit, "Invalid sample size: expected a positive integer.")
        .and output(/1 of them have a recurring charge and an invoiced period/).to_stdout
    end
  end

  context "without listed subscriptions" do
    let(:subscription_without_snapshot) { create(:subscription, organization:, customer: subscription.customer, plan: subscription.plan) }

    before do
      charge
      create_invoiced_period(subscription)
      create_invoiced_period(subscription_without_snapshot)
      create(:recurring_aggregation_snapshot, organization:, subscription:, charge:)
      create_invoiced_period(create(:subscription, organization:, customer: subscription.customer))
      create_invoiced_period(create(:subscription))
      stub_stdin(organization.id, "y", "", "5", csv_path)
    end

    it "samples the active subscriptions of the organization with a recurring charge and an invoiced period" do
      expect { task.invoke }.to output(
        /Organization has 3 active subscription\(s\)\.\n2 of them have a recurring charge and an invoiced period, sampled among those\./
      ).to_stdout

      expect(RecurringAggregationSnapshots::CompareUsageService).to have_received(:call).twice
      expect(RecurringAggregationSnapshots::CompareUsageService).to have_received(:call).with(subscription:)
      expect(RecurringAggregationSnapshots::CompareUsageService).to have_received(:call).with(subscription: subscription_without_snapshot)
    end
  end
end
