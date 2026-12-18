# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::CatalogWallets::Alerts::Object do
  # The type the API exposes, under the owner-free name shared with contract wallets.
  subject(:exposed_type) { LagoApiSchema.get_type("WalletAlert") }

  it "has the expected fields with correct types" do
    expect(exposed_type).to eq(described_class)
    expect(exposed_type.fields.keys).to match_array(%w[id walletId code name alertType direction thresholds createdAt updatedAt])
    expect(exposed_type).to have_field(:id).of_type("ID!")
    expect(exposed_type).to have_field(:wallet_id).of_type("ID!")
    expect(exposed_type).to have_field(:code).of_type("String!")
    expect(exposed_type).to have_field(:name).of_type("String")
    expect(exposed_type).to have_field(:alert_type).of_type("WalletAlertTypeEnum!")
    expect(exposed_type).to have_field(:direction).of_type("DirectionEnum!")
    expect(exposed_type).to have_field(:thresholds).of_type("[AlertThreshold!]!")
    expect(exposed_type).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(exposed_type).to have_field(:updated_at).of_type("ISO8601DateTime!")
  end

  describe "#wallet_id" do
    context "with a contract wallet alert" do
      let(:alert) { create(:catalog_wallet_alert) }

      it "is the contract wallet" do
        expect(run_graphql_field("WalletAlert.walletId", alert)).to eq(alert.catalog_wallet_id)
      end
    end

    context "with a plan wallet alert" do
      let(:alert) { create(:plan_wallet_alert) }

      it "is the plan wallet" do
        expect(run_graphql_field("WalletAlert.walletId", alert)).to eq(alert.plan_wallet_id)
      end
    end
  end
end
