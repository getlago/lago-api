# frozen_string_literal: true

require "rails_helper"

require "rake"

RSpec.describe "migrations:delete_terminated_contracts_recurring_snapshots" do # rubocop:disable RSpec/DescribeClass
  let(:task) { Rake::Task["migrations:delete_terminated_contracts_recurring_snapshots"] }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:product) { create(:product, organization:) }
  let(:finished_contract) { create(:contract, :terminated, organization:, customer:) }
  let(:billing_contract) { create(:contract, :terminated, organization:, customer:) }
  let(:active_contract) { create(:contract, organization:, customer:) }

  let(:other_organization) { create(:organization) }
  let(:other_finished_contract) do
    create(:contract, :terminated, organization: other_organization, customer: create(:customer, organization: other_organization))
  end

  let(:billing_snapshot) { create(:contract_recurring_aggregation_snapshot, organization:, contract: billing_contract, product:) }
  let(:active_snapshot) { create(:contract_recurring_aggregation_snapshot, organization:, contract: active_contract, product:) }
  let(:other_finished_snapshot) do
    create(:contract_recurring_aggregation_snapshot, organization: other_organization, contract: other_finished_contract,
      product: create(:product, organization: other_organization))
  end

  before do
    Rake.application.rake_require("tasks/migrations/delete_terminated_contracts_recurring_snapshots")
    Rake::Task.define_task(:environment)
    task.reenable

    billing_snapshot
    active_snapshot
    other_finished_snapshot
    create(:contract_recurring_aggregation_snapshot, organization:, contract: finished_contract, product:, to_datetime: 2.months.ago)
    create(:contract_recurring_aggregation_snapshot, organization:, contract: finished_contract, product:, to_datetime: 1.month.ago)
    # Its final close is still pending
    create(:billing_operation, organization:, customer:, contract_rate_card: create(:contract_rate_card, organization:, contract: billing_contract))
  end

  around do |example|
    ENV["ORGANIZATION_ID"] = organization.id
    example.run
  ensure
    ENV["ORGANIZATION_ID"] = nil
  end

  context "without DRY_RUN" do
    it "lists the snapshots it would delete and deletes nothing" do
      expect { task.invoke }
        .to output(
          a_string_including(
            "[DRY RUN]",
            "contract=#{finished_contract.id} organization=#{organization.id} snapshots=2",
            "Contracts: 1, snapshots to delete: 2."
          )
        ).to_stdout
        .and not_change(ContractRecurringAggregationSnapshot, :count)
    end
  end

  context "when DRY_RUN is false" do
    around do |example|
      ENV["DRY_RUN"] = "false"
      example.run
    ensure
      ENV["DRY_RUN"] = nil
    end

    it "deletes the snapshots of the organization's terminated contracts whose billing is finished" do
      expect { task.invoke }.to output(a_string_including("[LIVE]", "Contracts: 1, snapshots deleted: 2.")).to_stdout

      expect(ContractRecurringAggregationSnapshot.all).to match_array([billing_snapshot, active_snapshot, other_finished_snapshot])
    end

    context "without ORGANIZATION_ID" do
      before { ENV["ORGANIZATION_ID"] = nil }

      it "deletes them in every organization" do
        expect { task.invoke }.to output(a_string_including("Contracts: 2, snapshots deleted: 3.")).to_stdout

        expect(ContractRecurringAggregationSnapshot.all).to match_array([billing_snapshot, active_snapshot])
      end
    end
  end
end
