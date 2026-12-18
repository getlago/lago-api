# frozen_string_literal: true

require "rails_helper"

RSpec.describe "exports_commitments view" do # rubocop:disable RSpec/DescribeClass
  let(:organization) { create(:organization) }
  let(:plan) { create(:plan, organization:) }
  let(:override_plan) { create(:plan, organization:, parent: plan) }
  let!(:commitment) { create(:commitment, plan:, amount_cents: 10_000, invoice_display_name: "Minimum spend") }
  let!(:override_commitment) { create(:commitment, plan: override_plan, amount_cents: 25_000, invoice_display_name: nil) }

  it "exposes the commitments of plans and override plans" do
    rows = ActiveRecord::Base.connection.select_all("SELECT * FROM exports_commitments").map(&:symbolize_keys)

    expect(rows).to contain_exactly(
      {
        organization_id: organization.id,
        lago_id: commitment.id,
        lago_plan_id: plan.id,
        commitment_type: "minimum_commitment",
        amount_cents: 10_000,
        invoice_display_name: "Minimum spend",
        created_at: commitment.reload.created_at,
        updated_at: commitment.updated_at
      },
      {
        organization_id: organization.id,
        lago_id: override_commitment.id,
        lago_plan_id: override_plan.id,
        commitment_type: "minimum_commitment",
        amount_cents: 25_000,
        invoice_display_name: nil,
        created_at: override_commitment.reload.created_at,
        updated_at: override_commitment.updated_at
      }
    )
  end

  it "keeps the commitments of discarded plans" do
    plan.discard!

    lago_ids = ActiveRecord::Base.connection.select_values("SELECT lago_id FROM exports_commitments")

    expect(lago_ids).to include(commitment.id)
  end
end
