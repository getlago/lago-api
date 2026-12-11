# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261211092822_add_coverage_not_null_check_constraints_to_billing_operations")
require Rails.root.join("db/migrate/20261211092826_not_null_coverage_on_billing_operations")

RSpec.describe NotNullCoverageOnBillingOperations do
  subject(:migrate) do
    # The example's transaction keeps the write-blocking lock taken when adding the checks.
    # A deploy commits the first migration before validation.
    StrongMigrations::Checker.safety_assured do
      ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) }
    end
  end

  let(:coverage_started_at) { Time.zone.parse("2026-11-01 00:00:00") }
  let(:coverage_ended_at) { Time.zone.parse("2026-12-01 00:00:00") }
  let(:operation) { create(:billing_operation, coverage_started_at:, coverage_ended_at:) }

  before do
    operation
    ActiveRecord::Migration.suppress_messages do
      described_class.new.migrate(:down)
      AddCoverageNotNullCheckConstraintsToBillingOperations.new.migrate(:down)
    end
    BillingOperation.reset_column_information
  end

  after do
    # The migration flips nullability, so the cached columns no longer match the table.
    BillingOperation.reset_column_information
  end

  def write_in_savepoint(**attributes)
    ActiveRecord::Base.transaction(requires_new: true) { operation.update_columns(**attributes) } # rubocop:disable Rails/SkipsModelValidations
  end

  def add_coverage_checks
    ActiveRecord::Migration.suppress_messages { AddCoverageNotNullCheckConstraintsToBillingOperations.new.migrate(:up) }
  end

  it "makes both coverage bounds nullable again when both migrations are rolled back" do
    expect(BillingOperation.columns_hash.values_at("coverage_started_at", "coverage_ended_at").map(&:null)).to eq([true, true])
    expect { write_in_savepoint(coverage_started_at: nil) }.not_to raise_error
    expect { write_in_savepoint(coverage_ended_at: nil) }.not_to raise_error
  end

  it "keeps the coverage of existing operations across down and up" do
    add_coverage_checks
    migrate

    operation.reload
    expect(operation.coverage_started_at).to eq(coverage_started_at)
    expect(operation.coverage_ended_at).to eq(coverage_ended_at)
  end

  it "refuses a missing coverage bound once migrated up, without leaving check constraints" do
    add_coverage_checks
    migrate
    BillingOperation.reset_column_information

    expect(BillingOperation.columns_hash.values_at("coverage_started_at", "coverage_ended_at").map(&:null)).to eq([false, false])
    expect { write_in_savepoint(coverage_started_at: nil) }.to raise_error(ActiveRecord::NotNullViolation)
    expect { write_in_savepoint(coverage_ended_at: nil) }.to raise_error(ActiveRecord::NotNullViolation)
    expect(ActiveRecord::Base.connection.check_constraints(:billing_operations).map(&:name))
      .not_to include("billing_operations_coverage_started_at_null", "billing_operations_coverage_ended_at_null")
  end

  context "when an operation is missing a coverage bound" do
    before { operation.update_columns(coverage_ended_at: nil) } # rubocop:disable Rails/SkipsModelValidations

    it "fails without changing the operation, then migrates once the operation has its bound" do
      add_coverage_checks

      expect { ActiveRecord::Base.transaction(requires_new: true) { migrate } }
        .to raise_error(ActiveRecord::StatementInvalid, /billing_operations_coverage_ended_at_null/)
      expect(operation.reload.coverage_ended_at).to be_nil
      expect(ActiveRecord::Base.connection.check_constraints(:billing_operations).map(&:name))
        .to include("billing_operations_coverage_started_at_null", "billing_operations_coverage_ended_at_null")

      operation.update_columns(coverage_ended_at:) # rubocop:disable Rails/SkipsModelValidations
      migrate
      BillingOperation.reset_column_information

      expect(BillingOperation.columns_hash.values_at("coverage_started_at", "coverage_ended_at").map(&:null)).to eq([false, false])
    end
  end
end
