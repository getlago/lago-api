# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261211092822_add_coverage_not_null_check_constraints_to_billing_operations")

RSpec.describe AddCoverageNotNullCheckConstraintsToBillingOperations do
  subject(:migrate) { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } }

  let(:coverage_started_at) { Time.zone.parse("2026-11-01 00:00:00") }
  let(:coverage_ended_at) { Time.zone.parse("2026-12-01 00:00:00") }
  let(:operation) { create(:billing_operation, coverage_started_at:, coverage_ended_at:) }

  before do
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
    operation
  end

  def write_in_savepoint(**attributes)
    ActiveRecord::Base.transaction(requires_new: true) { operation.update_columns(**attributes) } # rubocop:disable Rails/SkipsModelValidations
  end

  it "preserves missing bounds on legacy operations and allows writing valid bounds" do
    write_in_savepoint(coverage_started_at: nil, coverage_ended_at: nil)

    migrate

    expect(operation.reload.values_at(:coverage_started_at, :coverage_ended_at)).to eq([nil, nil])

    write_in_savepoint(coverage_started_at:, coverage_ended_at:)

    expect(operation.reload.values_at(:coverage_started_at, :coverage_ended_at)).to eq([coverage_started_at, coverage_ended_at])
  end

  it "rejects a write missing either coverage bound" do
    migrate

    expect { write_in_savepoint(coverage_started_at: nil) }
      .to raise_error(ActiveRecord::CheckViolation, /billing_operations_coverage_started_at_null/)
    expect { write_in_savepoint(coverage_ended_at: nil) }
      .to raise_error(ActiveRecord::CheckViolation, /billing_operations_coverage_ended_at_null/)
  end

  it "allows missing coverage bounds again after rollback" do
    migrate
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }

    write_in_savepoint(coverage_started_at: nil, coverage_ended_at: nil)
    expect(operation.reload.values_at(:coverage_started_at, :coverage_ended_at)).to eq([nil, nil])
  end
end
