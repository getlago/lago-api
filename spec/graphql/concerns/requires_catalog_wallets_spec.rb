# frozen_string_literal: true

require "rails_helper"

module RequiresCatalogWalletsSpec
  class ThingType < Types::BaseObject
    field :ok, Boolean, null: false
  end

  # Built as the plan wallet operations are: the product catalog gate runs first.
  class GuardedMutation < Mutations::BaseMutation
    include RequiresProductCatalog
    include RequiresCatalogWallets

    graphql_name "GuardedByCatalogWallets"
    type ThingType

    def current_organization
      context[:current_organization]
    end

    def resolve(**args)
      {ok: true}
    end
  end

  class MutationType < Types::BaseObject
    field :guarded, mutation: GuardedMutation
  end

  class TestSchema < LagoApiSchema
    mutation(MutationType)
  end
end

RSpec.describe RequiresCatalogWallets do
  subject(:result) do
    RequiresCatalogWalletsSpec::TestSchema.execute(
      "mutation { guarded(input: {}) { ok } }",
      context: {current_organization: organization}
    )
  end

  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }

  context "when the organization is on catalog wallets" do
    it "allows the mutation" do
      expect(result["data"]["guarded"]["ok"]).to be(true)
    end
  end

  context "when the organization is on the product catalog but not on catalog wallets" do
    let(:feature_flags) { ["product_catalog"] }

    it "returns a forbidden error" do
      expect(result["errors"].first["extensions"]).to eq("status" => 403, "code" => "feature_unavailable")
    end
  end

  context "when the organization is on catalog wallets but not on the product catalog" do
    let(:feature_flags) { ["catalog_wallets"] }

    it "returns a forbidden error" do
      expect(result["errors"].first["extensions"]).to eq("status" => 403, "code" => "feature_unavailable")
    end
  end

  context "without a current organization" do
    let(:organization) { nil }

    it "returns a forbidden error" do
      expect(result["errors"].first["extensions"]).to eq("status" => 403, "code" => "feature_unavailable")
    end
  end

  describe "plan wallet operations" do
    let(:operations) do
      fields = LagoApiSchema.query.fields.merge(LagoApiSchema.mutation.fields)
      fields.select { |name, _| name.match?(/planWallet/i) }.transform_values(&:resolver)
    end

    it "are all guarded by the concern" do
      expect(operations.keys).to match_array(%w[
        planWallets planWallet planWalletCreditAllocations planWalletCreditAllocation planWalletAlerts planWalletAlert
        createPlanWallet updatePlanWallet destroyPlanWallet
        createPlanWalletCreditAllocation updatePlanWalletCreditAllocation destroyPlanWalletCreditAllocation
        createPlanWalletAlert updatePlanWalletAlert destroyPlanWalletAlert
      ])
      expect(operations.values).to all(be < described_class)
    end
  end
end
