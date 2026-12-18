# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20260904132835_create_billing_segments")
require Rails.root.join("db/migrate/20261217152740_drop_billing_segments")

RSpec.describe DropBillingSegments do
  subject(:migrate) { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } }

  let(:connection) { ActiveRecord::Base.lease_connection }

  before do
    unless connection.table_exists?(:billing_segments)
      ActiveRecord::Migration.suppress_messages { CreateBillingSegments.new.migrate(:up) }
    end
  end

  it "drops the legacy table and enum without dropping the operation segments table" do
    expect { migrate }
      .to change { connection.table_exists?(:billing_segments) }.from(true).to(false)
      .and change { connection.enum_types.to_h.key?("billing_segment_status") }.from(true).to(false)
    expect(connection.table_exists?(:billing_operation_segments)).to be(true)
  end

  it "limits lock waits when the connection has no timeout" do
    connection.execute("SET LOCAL lock_timeout = 0")

    expect { migrate }.to change { connection.select_value("SHOW lock_timeout") }.from("0").to("1s")
  end

  it "preserves a shorter lock timeout" do
    connection.execute("SET LOCAL lock_timeout = '500ms'")

    expect { migrate }.not_to change { connection.select_value("SHOW lock_timeout") }.from("500ms")
  end

  it "can run again when both the legacy table and enum are absent" do
    migrate

    expect { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } }
      .not_to change {
        [connection.table_exists?(:billing_segments), connection.enum_types.to_h.key?("billing_segment_status")]
      }.from([false, false])
  end

  it "raises on rollback because the dropped rows cannot be restored" do
    migrate

    expect { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) } }
      .to raise_error(ActiveRecord::IrreversibleMigration, /Dropped billing segment rows cannot be restored/)
  end
end
