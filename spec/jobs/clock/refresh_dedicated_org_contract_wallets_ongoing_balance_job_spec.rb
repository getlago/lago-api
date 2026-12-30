# frozen_string_literal: true

require "rails_helper"

describe Clock::RefreshDedicatedOrgContractWalletsOngoingBalanceJob, job: true do
  describe "#perform" do
    subject { described_class.perform_now }

    let_it_be(:target_organization) { create(:organization) }
    let_it_be(:other_organization) { create(:organization) }
    let_it_be(:target_contract) { create(:contract, customer: create(:customer, organization: target_organization), awaiting_wallet_refresh: true) }
    let_it_be(:terminated_contract) do
      create(:contract, :terminated, customer: create(:customer, organization: target_organization), awaiting_wallet_refresh: true)
    end
    let_it_be(:other_contract) { create(:contract, customer: create(:customer, organization: other_organization), awaiting_wallet_refresh: true) }
    let_it_be(:unflagged_contract) { create(:contract, customer: create(:customer, organization: target_organization)) }
    let_it_be(:pending_contract) do
      create(:contract, :pending, customer: create(:customer, organization: target_organization), awaiting_wallet_refresh: true)
    end
    let_it_be(:canceled_contract) do
      create(:contract, :canceled, customer: create(:customer, organization: target_organization), awaiting_wallet_refresh: true)
    end

    context "when the dedicated org list is empty" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", []) }

      context "when premium", :premium do
        it "does not enqueue any refresh job" do
          subject
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
        end
      end
    end

    context "when the dedicated org list contains the target organization" do
      before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", [target_organization.id]) }

      context "when freemium" do
        it "does not enqueue any refresh job" do
          subject
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
        end
      end

      context "when premium", :premium do
        it "enqueues refresh jobs for flagged active or terminated contracts in the target organization only" do
          subject
          expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(target_contract)
          expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(terminated_contract)
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(other_contract)
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(unflagged_contract)
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(pending_contract)
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(canceled_contract)
        end

        context "when the target contract's customer has a tax error" do
          before do
            create(:error_detail, owner: target_contract.customer, error_code: ErrorDetail.error_codes[:tax_error])
          end

          it "does not enqueue the refresh job for that contract" do
            subject
            expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(target_contract)
            expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(terminated_contract)
          end
        end
      end
    end
  end

  context "when a dedicated organization is deactivated", :premium do
    include_context "with self-serve enabled"

    let(:organization) { create(:organization, :deactivated) }

    before do
      stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", [organization.id])
      create(:contract, organization:, customer: create(:customer, organization:), awaiting_wallet_refresh: true)
    end

    it "enqueues nothing" do
      described_class.perform_now

      expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
    end
  end
end
