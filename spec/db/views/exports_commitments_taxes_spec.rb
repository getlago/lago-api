# frozen_string_literal: true

require "rails_helper"

RSpec.describe "exports_commitments_taxes view" do # rubocop:disable RSpec/DescribeClass
  let(:organization) { create(:organization) }
  let(:plan) { create(:plan, organization:) }
  let(:commitment) { create(:commitment, plan:) }
  let(:tax) { create(:tax, organization:) }
  let!(:applied_tax) { create(:commitment_applied_tax, commitment:, tax:, organization:) }

  it "exposes the taxes of commitments with their commitment and tax ids" do
    rows = ActiveRecord::Base.connection.select_all("SELECT * FROM exports_commitments_taxes").map(&:symbolize_keys)

    expect(rows).to contain_exactly(
      {
        organization_id: organization.id,
        lago_id: applied_tax.id,
        lago_commitment_id: commitment.id,
        lago_tax_id: tax.id,
        created_at: applied_tax.reload.created_at,
        updated_at: applied_tax.updated_at
      }
    )
  end
end
