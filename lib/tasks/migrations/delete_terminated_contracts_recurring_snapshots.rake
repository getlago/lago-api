# frozen_string_literal: true

# Deletes the recurring aggregation snapshots of terminated contracts whose billing is finished.
#
# Only a contract reads its snapshots, and the pruning of older periods runs on its next write, which never
# comes after a termination. The last billing of a terminated contract deletes them from now on: this task
# removes the rows written before. A contract whose billing is finished stays so, so the task is idempotent.
#
# Usage:
#   # 1. Preview for a single organization (no writes):
#   lago exec api bundle exec rails migrations:delete_terminated_contracts_recurring_snapshots ORGANIZATION_ID=<uuid>
#
#   # 2. Apply for that organization:
#   lago exec api bundle exec rails migrations:delete_terminated_contracts_recurring_snapshots \
#     DRY_RUN=false ORGANIZATION_ID=<uuid>
#
#   # 3. Apply for every organization (drop ORGANIZATION_ID):
#   lago exec api bundle exec rails migrations:delete_terminated_contracts_recurring_snapshots DRY_RUN=false
class DeleteTerminatedContractsRecurringSnapshots
  def self.call(...) = new(...).call

  def initialize(organization_id: nil, dry_run: true)
    @organization_id = organization_id
    @dry_run = dry_run
  end

  # One entry per contract, with the number of snapshots deleted, or that would be
  def call
    contracts.find_each.filter_map do |contract|
      next unless contract.billing_finished?

      snapshots = ContractRecurringAggregationSnapshot.where(organization_id: contract.organization_id, contract_id: contract.id)

      {
        contract_id: contract.id,
        organization_id: contract.organization_id,
        snapshots_count: dry_run ? snapshots.count : snapshots.delete_all
      }
    end
  end

  private

  attr_reader :organization_id, :dry_run

  def contracts
    snapshots = ContractRecurringAggregationSnapshot.all
    contracts = Contract.terminated

    if organization_id
      snapshots = snapshots.where(organization_id:)
      contracts = contracts.where(organization_id:)
    end

    contracts.where(id: snapshots.select(:contract_id))
  end
end

namespace :migrations do
  desc "Delete the recurring aggregation snapshots of terminated contracts whose billing is finished. " \
    "Set ORGANIZATION_ID to run for one organization. Dry run unless DRY_RUN=false."
  task delete_terminated_contracts_recurring_snapshots: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    mode = dry_run ? "DRY RUN" : "LIVE"
    organization_id = ENV["ORGANIZATION_ID"].presence

    puts "Deleting the recurring snapshots of terminated contracts whose billing is finished [#{mode}] " \
      "(organization: #{organization_id || "all"})..."

    report = DeleteTerminatedContractsRecurringSnapshots.call(organization_id:, dry_run:)

    report.each do |entry|
      puts "  contract=#{entry[:contract_id]} organization=#{entry[:organization_id]} snapshots=#{entry[:snapshots_count]}"
    end

    puts "Done [#{mode}]. Contracts: #{report.size}, snapshots #{dry_run ? "to delete" : "deleted"}: " \
      "#{report.sum { it[:snapshots_count] }}."
  end
end
