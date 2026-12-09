# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261209150124_add_billing_scope_to_plan_rate_cards")

RSpec.describe AddBillingScopeToPlanRateCards do
  subject(:migrate) { ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:up) } }

  let(:existing_card) { create(:plan_rate_card) }
  let(:new_card) { create(:plan_rate_card) }

  before do
    existing_card
    ActiveRecord::Migration.suppress_messages { described_class.new.migrate(:down) }
  end

  after { PlanRateCard.reset_column_information }

  it "preserves segment billing for existing cards, defaults new cards to cycle and can be retried" do
    migrate
    migrate

    expect(existing_card.reload.billing_scope).to eq("segment")
    expect(new_card.reload.billing_scope).to eq("cycle")
    expect(PlanRateCard.columns_hash.fetch("billing_scope").default).to eq("cycle")
    expect(PlanRateCard.columns_hash.fetch("billing_scope").null).to be(false)
  end
end
