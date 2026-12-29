# frozen_string_literal: true

require "rails_helper"

describe Clock::RefreshContractWalletsOngoingBalanceJob, job: true do
  describe "#perform" do
    subject { described_class.perform_now }

    let_it_be(:organization) { create(:organization) }
    let_it_be(:active_contract) { create(:contract, customer: create(:customer, organization:), awaiting_wallet_refresh: true) }
    let_it_be(:terminated_contract) { create(:contract, :terminated, customer: create(:customer, organization:), awaiting_wallet_refresh: true) }
    let_it_be(:unflagged_contract) { create(:contract, customer: create(:customer, organization:)) }
    let_it_be(:pending_contract) { create(:contract, :pending, customer: create(:customer, organization:), awaiting_wallet_refresh: true) }
    let_it_be(:canceled_contract) { create(:contract, :canceled, customer: create(:customer, organization:), awaiting_wallet_refresh: true) }

    context "when freemium" do
      it "does not enqueue any refresh job" do
        subject
        expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
      end
    end

    context "when premium", :premium do
      it "enqueues a refresh job for each flagged active or terminated contract" do
        subject
        expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(active_contract)
        expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(terminated_contract)
      end

      context "when the organization is deactivated" do
        include_context "with self-serve enabled"

        let(:paused_organization) { create(:organization, :deactivated) }
        let!(:paused_contract) do
          create(:contract, organization: paused_organization, customer: create(:customer, organization: paused_organization),
            awaiting_wallet_refresh: true)
        end

        it "leaves its contracts awaiting" do
          subject
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(paused_contract)
          expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(active_contract)
        end
      end

      it "does not enqueue a refresh job for unflagged, pending or canceled contracts" do
        subject
        expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(unflagged_contract)
        expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(pending_contract)
        expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(canceled_contract)
      end

      context "when the customer has a tax error" do
        before { create(:error_detail, owner: active_contract.customer, error_code: ErrorDetail.error_codes[:tax_error]) }

        it "does not enqueue a refresh job for the contract" do
          subject
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued.with(active_contract)
          expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(terminated_contract)
        end
      end

      context "when the contract's organization is handled by the dedicated worker" do
        before { stub_const("Utils::DedicatedWorkerConfig::ORGANIZATION_IDS", [organization.id]) }

        it "does not enqueue a refresh job for contracts in the dedicated organization" do
          subject
          expect(CatalogWallets::RefreshJob).not_to have_been_enqueued
        end

        context "with a flagged contract in a non-dedicated organization" do
          let(:other_contract) { create(:contract, awaiting_wallet_refresh: true) }

          before { other_contract }

          it "still enqueues a refresh job for the contract outside the dedicated list" do
            subject
            expect(CatalogWallets::RefreshJob).to have_been_enqueued.with(other_contract)
          end
        end
      end
    end
  end
end
