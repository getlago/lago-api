# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::PlanEntitlementsQuery do
  subject(:result) { described_class.call(organization:, filters: {catalog_plan_id: catalog_plan.id}) }

  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:old_row) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: create(:feature, organization:), created_at: 2.days.ago) }
  let(:new_row) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: create(:feature, organization:), created_at: 1.day.ago) }

  before do
    new_row
    old_row
    discarded = create(:feature, organization:)
    create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: discarded)
    discarded.discard!
    create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: old_row.feature)
  end

  it "returns the entitlements of the catalog plan whose feature is kept" do
    expect(result).to be_success
    expect(result.entitlements).to match_array([old_row, new_row])
  end

  context "with a page" do
    subject(:result) { described_class.call(organization:, pagination: {page: 2, limit: 1}, filters: {catalog_plan_id: catalog_plan.id}) }

    it "returns the page of the list, newest first" do
      expect(result.entitlements).to eq([old_row])
      expect(result.entitlements.total_count).to eq(2)
    end
  end

  context "with a cursor" do
    subject(:result) { described_class.call(organization:, pagination: cursor, filters: {catalog_plan_id: catalog_plan.id}) }

    let(:cursor) { CursorPagination::Cursor.new(table: "entitlement_entitlements", limit: 1) }

    it "returns the newest page" do
      expect(CursorPagination::Page.new(records: result.entitlements, cursor:).records).to eq([new_row])
    end
  end
end
