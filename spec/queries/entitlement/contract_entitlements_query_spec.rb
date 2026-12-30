# frozen_string_literal: true

require "rails_helper"

RSpec.describe Entitlement::ContractEntitlementsQuery do
  subject(:result) { described_class.call(organization:, filters: {contract_id: contract.id}) }

  let(:organization) { create(:organization) }
  let(:catalog_plan) { create(:catalog_plan, organization:) }
  let(:contract) { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:) }
  let(:seats) { create(:feature, organization:) }
  let(:sso) { create(:feature, organization:) }
  let(:storage) { create(:feature, organization:) }
  let(:discarded) { create(:feature, organization:) }
  let(:seats_plan_row) { create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: seats, created_at: 2.days.ago) }
  let(:storage_contract_row) { create(:entitlement, :contract, organization:, contract:, feature: storage, created_at: 1.day.ago) }

  context "with a catalog plan" do
    before do
      seats_plan_row
      storage_contract_row
      # The contract overrides seats: the catalog plan row still grants it.
      create(:entitlement, :contract, organization:, contract:, feature: seats)
      # The contract removed sso.
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: sso)
      create(:subscription_feature_removal, :contract, organization:, contract:, feature: sso)
      create(:entitlement, :catalog_plan, organization:, catalog_plan:, feature: discarded)
      discarded.discard!
      # Rows of another catalog plan and another contract.
      create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: storage)
      other_contract = create(:contract, organization:, customer: contract.customer, catalog_plan:)
      create(:entitlement, :contract, organization:, contract: other_contract, feature: sso)
    end

    it "returns the row granting each feature that applies to the contract" do
      expect(result).to be_success
      expect(result.entitlements).to match_array([seats_plan_row, storage_contract_row])
    end

    context "with a page" do
      subject(:result) { described_class.call(organization:, pagination: {page: 2, limit: 1}, filters: {contract_id: contract.id}) }

      it "returns the page of the granting rows, newest first" do
        expect(result.entitlements).to eq([seats_plan_row])
        expect(result.entitlements.total_count).to eq(2)
      end
    end
  end

  context "with a contract that doesn't follow its catalog plan" do
    let(:contract) { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:, sync_from_plan: false) }

    before { [seats_plan_row, storage_contract_row] }

    it "returns only the contract rows" do
      expect(result.entitlements).to eq([storage_contract_row])
    end
  end

  context "with a contract without a catalog plan" do
    let(:catalog_plan) { nil }

    before do
      storage_contract_row
      create(:entitlement, :catalog_plan, organization:, catalog_plan: create(:catalog_plan, organization:), feature: seats)
    end

    it "returns only the contract rows" do
      expect(result.entitlements).to eq([storage_contract_row])
    end
  end

  context "with a contract of another organization" do
    subject(:result) { described_class.call(organization: create(:organization), filters: {contract_id: contract.id}) }

    it "fails with contract not found" do
      expect(result).not_to be_success
      expect(result.error.error_code).to eq("contract_not_found")
    end
  end
end
