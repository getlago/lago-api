# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::ActivityLogs::Object do
  subject { described_class }

  it do
    expect(subject).to have_field(:activity_id).of_type("ID!")
    expect(subject).to have_field(:activity_object).of_type("JSON")
    expect(subject).to have_field(:activity_object_changes).of_type("JSON")
    expect(subject).to have_field(:activity_source).of_type("ActivitySourceEnum!")
    expect(subject).to have_field(:activity_type).of_type("ActivityTypeEnum!")
    expect(subject).to have_field(:api_key).of_type("SanitizedApiKey")
    expect(subject).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:external_customer_id).of_type("String")
    expect(subject).to have_field(:external_subscription_id).of_type("String")
    expect(subject).to have_field(:logged_at).of_type("ISO8601DateTime!")
    expect(subject).to have_field(:organization).of_type("Organization")
    expect(subject).to have_field(:resource).of_type("ActivityLogResourceObject")
    expect(subject).to have_field(:user_email).of_type("String")
  end

  describe "#resource", clickhouse: true do
    subject(:resource) { run_graphql_field("ActivityLog.resource", activity_log) }

    let(:membership) { create(:membership, organization: create(:organization, feature_flags:)) }
    let(:feature_flags) { %w[product_catalog catalog_wallets] }
    let(:organization) { membership.organization }
    let(:credit_allocation) { create(:plan_wallet_credit_allocation, organization:) }
    let(:activity_log) do
      build(:clickhouse_activity_log, membership:, resource: credit_allocation, activity_type: "plan_wallet_credit_allocation.created")
    end

    it "resolves a plan credit allocation to its record" do
      expect(resource).to eq(credit_allocation)
    end

    context "when the resource is a deleted contract wallet" do
      let(:contract_wallet) { create(:catalog_wallet, organization:, deleted_at: Time.current) }
      let(:activity_log) do
        build(:clickhouse_activity_log, membership:, resource: contract_wallet, activity_type: "contract_wallet.deleted")
      end

      it "still resolves the wallet, as other soft-deleted resources" do
        expect(resource).to eq(contract_wallet)
      end
    end

    context "without the catalog_wallets flag" do
      let(:feature_flags) { %w[product_catalog] }

      it "resolves no wallet record, as the wallet queries answer feature_unavailable" do
        expect(resource).to be_nil
      end
    end
  end
end
