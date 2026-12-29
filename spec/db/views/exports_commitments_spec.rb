# frozen_string_literal: true

require "rails_helper"

RSpec.describe "exports_commitments view" do # rubocop:disable RSpec/DescribeClass
  let(:organization) { create(:organization) }
  let(:plan) { create(:plan, organization:, amount_currency: "EUR") }
  let(:override_plan) { create(:plan, organization:, parent: plan, amount_currency: "EUR") }
  let!(:commitment) { create(:commitment, plan:, amount_cents: 10_000, invoice_display_name: "Minimum spend") }
  let!(:override_commitment) { create(:commitment, plan: override_plan, amount_cents: 25_000, invoice_display_name: nil) }

  def row_for(commitment)
    ActiveRecord::Base.connection.select_all("SELECT * FROM exports_commitments")
      .to_a.find { |row| row["lago_id"] == commitment.id }&.symbolize_keys
  end

  it "exposes the commitments of plans and override plans with their plan currency" do
    rows = ActiveRecord::Base.connection.select_all("SELECT * FROM exports_commitments").map(&:symbolize_keys)

    expect(rows).to contain_exactly(
      {
        organization_id: organization.id,
        lago_id: commitment.id,
        lago_plan_id: plan.id,
        commitment_type: "minimum_commitment",
        amount_cents: 10_000,
        amount_currency: "EUR",
        invoice_display_name: "Minimum spend",
        created_at: commitment.reload.created_at,
        updated_at: [commitment.updated_at, plan.reload.updated_at].max
      },
      {
        organization_id: organization.id,
        lago_id: override_commitment.id,
        lago_plan_id: override_plan.id,
        commitment_type: "minimum_commitment",
        amount_cents: 25_000,
        amount_currency: "EUR",
        invoice_display_name: nil,
        created_at: override_commitment.reload.created_at,
        updated_at: [override_commitment.updated_at, override_plan.reload.updated_at].max
      }
    )
  end

  it "takes updated_at from the plan when the plan changed last" do
    travel_to(1.hour.from_now) { plan.update!(amount_currency: "USD") }

    expect(row_for(commitment)).to include(amount_currency: "USD", updated_at: plan.reload.updated_at)
  end

  it "keeps the commitments of discarded plans, with their currency" do
    plan.discard!

    expect(row_for(commitment)).to include(amount_currency: "EUR")
  end
end
