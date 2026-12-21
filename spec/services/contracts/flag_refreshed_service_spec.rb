# frozen_string_literal: true

require "rails_helper"

RSpec.describe Contracts::FlagRefreshedService, :premium do
  subject(:result) { described_class.call(organization_id:, external_contract_id:) }

  let_it_be(:organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:customer) { create(:customer, organization:) }

  let(:organization_id) { organization.id }
  let(:external_contract_id) { contract.external_id }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:wallet_terminated_at) { nil }

  before do
    create(:contract_usage_amount_alert, organization:, contract_external_id: contract.external_id)
    create(:catalog_wallet, organization: contract.organization, customer: contract.customer, contract:, terminated_at: wallet_terminated_at)
  end

  it "tracks the contract activity" do
    expect { result }.to change(UsageMonitoring::ContractActivity, :count).by(1)

    expect(result).to be_success
    expect(UsageMonitoring::ContractActivity.sole).to have_attributes(
      organization_id: organization.id,
      contract_id: contract.id
    )
  end

  it "flags the contract for the clock without enqueueing a refresh" do
    expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

    expect(contract.reload.awaiting_wallet_refresh).to be(true)
  end

  it "lets the clock refresh the contract wallets" do
    result

    expect { Clock::RefreshContractWalletsOngoingBalanceJob.perform_now }
      .to have_enqueued_job(CatalogWallets::RefreshJob).with(contract)
  end

  it "looks the contract up once" do
    statements = capture_sql { result }

    expect(statements.grep(/FROM "contracts" WHERE .*"contracts"\."external_id"/).size).to eq(1)
  end

  context "when the contract is already flagged" do
    let(:contract) { create(:contract, organization:, customer:, awaiting_wallet_refresh: true) }

    it "writes no contract row" do
      statements = capture_sql { result }

      expect(statements.grep(/UPDATE "contracts"/)).to eq([])
      expect(contract.reload.awaiting_wallet_refresh).to be(true)
    end
  end

  context "when tracking the contract activity fails" do
    before do
      allow(UsageMonitoring::TrackContractActivityService).to receive(:call!).and_raise(StandardError, "boom")
    end

    it "flags the contract before the failure" do
      expect { result }.to raise_error(StandardError, "boom")

      expect(contract.reload.awaiting_wallet_refresh).to be(true)
    end
  end

  context "when the customer has a v1 wallet" do
    before { create(:wallet, customer:) }

    it "does not flag the customer" do
      result

      expect(customer.reload.awaiting_wallet_refresh).to be(false)
      expect(contract.reload.awaiting_wallet_refresh).to be(true)
    end
  end

  context "when the contract's only wallet is terminated" do
    let(:wallet_terminated_at) { 1.day.ago }

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(result).to be_success
      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end

    it "tracks the contract activity" do
      expect { result }.to change(UsageMonitoring::ContractActivity, :count).by(1)
    end
  end

  context "when a pending replacement shares the external id" do
    let(:pending_contract) { create(:contract, :pending, organization:, customer:, external_id: contract.external_id) }

    before { create(:catalog_wallet, organization:, customer:, contract: pending_contract) }

    it "tracks the active contract only" do
      expect { result }.to change(UsageMonitoring::ContractActivity, :count).by(1)
      expect(UsageMonitoring::ContractActivity.sole.contract_id).to eq(contract.id)
    end

    it "flags the active contract only" do
      result

      expect(contract.reload.awaiting_wallet_refresh).to be(true)
      expect(pending_contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "when the contract is pending" do
    let(:contract) { create(:contract, :pending, organization:, customer:) }

    it "does not track the contract activity" do
      expect { result }.not_to change(UsageMonitoring::ContractActivity, :count)
      expect(result).to be_success
    end

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "when the only contract on the external id is terminated" do
    let(:contract) { create(:contract, :terminated, organization:, customer:) }

    it "does not track the contract activity" do
      expect { result }.not_to change(UsageMonitoring::ContractActivity, :count)
      expect(result).to be_success
    end

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "when the contract belongs to another organization" do
    let(:other_organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:contract) { create(:contract, organization: other_organization, customer: create(:customer, organization: other_organization)) }

    before do
      create(:contract_usage_amount_alert, organization: other_organization, contract_external_id: contract.external_id)
    end

    it "does not track the contract activity" do
      expect { result }.not_to change(UsageMonitoring::ContractActivity, :count)
      expect(result).to be_success
    end

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "when no contract has the external id" do
    let(:external_contract_id) { "unknown" }

    it "does not track any contract activity" do
      expect { result }.not_to change(UsageMonitoring::ContractActivity, :count)
      expect(result).to be_success
    end

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "when the organization does not exist" do
    let(:organization_id) { SecureRandom.uuid }

    it "does not track any contract activity" do
      expect { result }.not_to change(UsageMonitoring::ContractActivity, :count)
      expect(result).to be_success
    end

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "when the organization id is not a uuid" do
    let(:organization_id) { "not-a-uuid" }

    it "does not track any contract activity" do
      expect { result }.not_to change(UsageMonitoring::ContractActivity, :count)
      expect(result).to be_success
    end

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "when the catalog_wallets flag is off" do
    let(:organization) { create(:organization, feature_flags: %w[product_catalog]) }
    let(:customer) { create(:customer, organization:) }

    it "tracks the contract activity" do
      expect { result }.to change(UsageMonitoring::ContractActivity, :count).by(1)
      expect(result).to be_success
    end

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end

  context "when the product_catalog flag is off" do
    let(:organization) { create(:organization, feature_flags: %w[catalog_wallets]) }
    let(:customer) { create(:customer, organization:) }

    it "does not track the contract activity" do
      expect { result }.not_to change(UsageMonitoring::ContractActivity, :count)
      expect(result).to be_success
    end

    it "does not flag the contract" do
      expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

      expect(contract.reload.awaiting_wallet_refresh).to be(false)
    end
  end
end
