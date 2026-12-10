# frozen_string_literal: true

require "rails_helper"

RSpec.describe Clickhouse::ActivityLog, clickhouse: true do
  subject(:activity_log) { create(:clickhouse_activity_log) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:billable_metric) { create_default(:billable_metric) }
  let_it_be(:plan) { create_default(:plan) }
  let_it_be(:customer) { create_default(:customer) }

  it { is_expected.to belong_to(:organization) }
  it { is_expected.to belong_to(:resource) }
  it { is_expected.to belong_to(:customer).optional.with_primary_key(:external_id).with_foreign_key(:external_customer_id) }
  it { is_expected.to belong_to(:subscription).optional.with_primary_key(:external_id).with_foreign_key(:external_subscription_id) }
  it { is_expected.to belong_to(:user).optional }
  it { is_expected.to belong_to(:api_key).optional }

  it "reads the activity_logs table, which has no primary key" do
    expect(described_class.table_name).to eq("activity_logs")
    expect(described_class.primary_key).to be_nil
  end

  describe "#resource=" do
    subject(:activity_log) { build(:clickhouse_activity_log, resource: billable_metric) }

    it "stores the type and the id of the resource" do
      expect(activity_log.resource_type).to eq("BillableMetric")
      expect(activity_log.resource_id).to eq(billable_metric.id)
    end
  end

  describe "#customer" do
    subject(:activity_log) do
      build(:clickhouse_activity_log, customer: deleted_customer, external_subscription_id: nil)
    end

    let(:deleted_customer) { create(:customer, :deleted) }

    it "finds a discarded customer by its external id" do
      expect(activity_log.customer).to eq(deleted_customer)
    end
  end

  describe "activity and resource definitions" do
    it "defines the new product catalog activity types and resources" do
      expect(described_class::ACTIVITY_TYPES.slice(
        :rate_card_rate_created, :rate_card_rate_updated, :rate_card_rate_deleted,
        :plan_rate_card_created, :plan_rate_card_updated, :plan_rate_card_deleted,
        :plan_wallet_created, :plan_wallet_updated, :plan_wallet_deleted,
        :contract_rate_card_created, :contract_rate_card_updated, :contract_rate_card_deleted,
        :contract_wallet_created, :contract_wallet_updated, :contract_wallet_deleted,
        :contract_wallet_credit_allocation_created, :contract_wallet_credit_allocation_updated,
        :contract_wallet_credit_allocation_deleted,
        :plan_wallet_credit_allocation_created, :plan_wallet_credit_allocation_updated,
        :plan_wallet_credit_allocation_deleted,
        :contract_created, :contract_updated, :contract_published, :contract_started, :contract_terminated, :contract_canceled
      )).to eq(
        rate_card_rate_created: "rate_card_rate.created",
        rate_card_rate_updated: "rate_card_rate.updated",
        rate_card_rate_deleted: "rate_card_rate.deleted",
        plan_rate_card_created: "plan_rate_card.created",
        plan_rate_card_updated: "plan_rate_card.updated",
        plan_rate_card_deleted: "plan_rate_card.deleted",
        plan_wallet_created: "plan_wallet.created",
        plan_wallet_updated: "plan_wallet.updated",
        plan_wallet_deleted: "plan_wallet.deleted",
        contract_rate_card_created: "contract_rate_card.created",
        contract_rate_card_updated: "contract_rate_card.updated",
        contract_rate_card_deleted: "contract_rate_card.deleted",
        contract_wallet_created: "contract_wallet.created",
        contract_wallet_updated: "contract_wallet.updated",
        contract_wallet_deleted: "contract_wallet.deleted",
        contract_wallet_credit_allocation_created: "contract_wallet_credit_allocation.created",
        contract_wallet_credit_allocation_updated: "contract_wallet_credit_allocation.updated",
        contract_wallet_credit_allocation_deleted: "contract_wallet_credit_allocation.deleted",
        plan_wallet_credit_allocation_created: "plan_wallet_credit_allocation.created",
        plan_wallet_credit_allocation_updated: "plan_wallet_credit_allocation.updated",
        plan_wallet_credit_allocation_deleted: "plan_wallet_credit_allocation.deleted",
        contract_created: "contract.created",
        contract_updated: "contract.updated",
        contract_published: "contract.published",
        contract_started: "contract.started",
        contract_terminated: "contract.terminated",
        contract_canceled: "contract.canceled"
      )

      expect(described_class::RESOURCE_TYPES.slice(
        :rate_card_rate, :plan_rate_card, :plan_wallet, :contract_rate_card, :contract_wallet,
        :contract_wallet_credit_allocation, :plan_wallet_credit_allocation, :contract
      )).to eq(
        rate_card_rate: "RateCardRate",
        plan_rate_card: "PlanRateCard",
        plan_wallet: "PlanWallet",
        contract_rate_card: "ContractRateCard",
        contract_wallet: "CatalogWallet",
        contract_wallet_credit_allocation: "CatalogWalletCreditAllocation",
        plan_wallet_credit_allocation: "PlanWalletCreditAllocation",
        contract: "Contract"
      )
      expect(described_class::RESOURCE_TYPES_WITH_DISCARDED).to include(
        "RateCardRate", "PlanRateCard", "ContractRateCard", "PlanWallet", "CatalogWallet", "CatalogWalletCreditAllocation",
        "PlanWalletCreditAllocation"
      )
    end

    it "defines the plan entitlement activity types" do
      expect(described_class::ACTIVITY_TYPES.slice(:plan_entitlement_created, :plan_entitlement_updated, :plan_entitlement_deleted)).to eq(
        plan_entitlement_created: "plan_entitlement.created",
        plan_entitlement_updated: "plan_entitlement.updated",
        plan_entitlement_deleted: "plan_entitlement.deleted"
      )
    end

    it "defines the contract entitlement activity types" do
      expect(described_class::ACTIVITY_TYPES.slice(:contract_entitlement_created, :contract_entitlement_updated, :contract_entitlement_deleted)).to eq(
        contract_entitlement_created: "contract_entitlement.created",
        contract_entitlement_updated: "contract_entitlement.updated",
        contract_entitlement_deleted: "contract_entitlement.deleted"
      )
    end
  end

  describe "#resource" do
    subject(:activity_log) do
      build(:clickhouse_activity_log, organization:, resource_type: "RateCardRate", resource_id: rate_card_rate.id)
    end

    let(:organization) { create(:organization) }
    let(:rate_card_rate) { create(:rate_card_rate, organization:) }
    let(:other_organization_rate) { create(:rate_card_rate) }
    let(:other_organization_log) do
      build(
        :clickhouse_activity_log,
        organization: other_organization_rate.organization,
        resource_type: "RateCardRate",
        resource_id: rate_card_rate.id
      )
    end

    before do
      rate_card_rate.discard
    end

    it "finds a discarded resource only in the activity log organization" do
      expect(activity_log.resource).to eq(rate_card_rate)
      expect(other_organization_log.resource).to be_nil
    end

    context "with a deleted contract credit allocation" do
      subject(:activity_log) do
        build(
          :clickhouse_activity_log,
          organization:,
          resource_type: "CatalogWalletCreditAllocation",
          resource_id: credit_allocation.id
        )
      end

      let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, deleted_at: Time.current) }

      it "finds the deleted credit allocation" do
        expect(activity_log.resource).to eq(credit_allocation)
      end
    end

    context "with a deleted plan credit allocation" do
      subject(:activity_log) do
        build(
          :clickhouse_activity_log,
          organization:,
          resource_type: "PlanWalletCreditAllocation",
          resource_id: credit_allocation.id
        )
      end

      let(:credit_allocation) { create(:plan_wallet_credit_allocation, organization:, deleted_at: Time.current) }

      it "finds the deleted credit allocation" do
        expect(activity_log.resource).to eq(credit_allocation)
      end
    end
  end

  describe "#ensure_activity_id" do
    it "sets the activity_id if it is not set" do
      expect(activity_log.activity_id).to be_present
    end
  end
end
