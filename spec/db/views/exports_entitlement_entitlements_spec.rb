# frozen_string_literal: true

require "rails_helper"

RSpec.describe "exports_entitlement_entitlements view" do # rubocop:disable RSpec/DescribeClass
  let(:organization) { create(:organization) }
  let(:feature) { create(:feature, organization:) }
  let(:plan) { create(:plan, organization:) }
  let(:subscription) { create(:subscription, organization:) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:) }

  let(:plan_entitlement) { create(:entitlement, organization:, feature:, plan:) }
  let(:subscription_entitlement) { create(:entitlement, :subscription, organization:, feature:, subscription:) }
  let(:catalog_plan_entitlement) { create(:entitlement, :catalog_plan, organization:, feature:, catalog_plan:) }
  let(:contract_entitlement) { create(:entitlement, :contract, organization:, feature:, contract:) }
  let(:discarded_entitlement) do
    create(:entitlement, :catalog_plan, organization:, feature:, catalog_plan:, deleted_at: Time.zone.parse("2026-11-01T10:00:00Z"))
  end

  let(:result) { ActiveRecord::Base.connection.select_all("SELECT * FROM exports_entitlement_entitlements") }

  def row_for(entitlement)
    result.to_a.find { |row| row["lago_id"] == entitlement.id }&.symbolize_keys
  end

  before do
    plan_entitlement
    subscription_entitlement
    catalog_plan_entitlement
    contract_entitlement
    discarded_entitlement
  end

  it "exposes the v01 columns in their order, then the catalog plan and contract ids" do
    expect(result.columns).to eq(
      %w[
        lago_id
        organization_id
        lago_entitlement_feature_id
        lago_plan_id
        lago_subscription_id
        deleted_at
        created_at
        updated_at
        lago_catalog_plan_id
        lago_contract_id
      ]
    )
  end

  it "exports a catalog plan entitlement with its catalog plan id only" do
    catalog_plan_entitlement.reload

    expect(row_for(catalog_plan_entitlement)).to eq(
      lago_id: catalog_plan_entitlement.id,
      organization_id: organization.id,
      lago_entitlement_feature_id: feature.id,
      lago_plan_id: nil,
      lago_subscription_id: nil,
      deleted_at: nil,
      created_at: catalog_plan_entitlement.created_at,
      updated_at: catalog_plan_entitlement.updated_at,
      lago_catalog_plan_id: catalog_plan.id,
      lago_contract_id: nil
    )
  end

  it "exports a contract entitlement with its contract id only" do
    contract_entitlement.reload

    expect(row_for(contract_entitlement)).to eq(
      lago_id: contract_entitlement.id,
      organization_id: organization.id,
      lago_entitlement_feature_id: feature.id,
      lago_plan_id: nil,
      lago_subscription_id: nil,
      deleted_at: nil,
      created_at: contract_entitlement.created_at,
      updated_at: contract_entitlement.updated_at,
      lago_catalog_plan_id: nil,
      lago_contract_id: contract.id
    )
  end

  it "keeps the plan and subscription ids of plan and subscription entitlements" do
    expect(row_for(plan_entitlement)).to include(
      lago_plan_id: plan.id,
      lago_subscription_id: nil,
      lago_catalog_plan_id: nil,
      lago_contract_id: nil
    )
    expect(row_for(subscription_entitlement)).to include(
      lago_plan_id: nil,
      lago_subscription_id: subscription.id,
      lago_catalog_plan_id: nil,
      lago_contract_id: nil
    )
  end

  it "exports discarded entitlements with their deleted_at" do
    expect(row_for(discarded_entitlement)).to include(
      deleted_at: Time.zone.parse("2026-11-01T10:00:00Z"),
      lago_catalog_plan_id: catalog_plan.id
    )
  end
end
