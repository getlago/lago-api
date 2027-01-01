# frozen_string_literal: true

require "rails_helper"

RSpec.describe Wallets::TerminateService do
  subject(:terminate_service) { described_class.new(wallet:) }

  before_all do
    create_default(:plan)
  end

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }
  let_it_be(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, customer:) }
  let(:wallet) { create(:wallet, customer:) }

  describe "#call" do
    before do
      subscription
      wallet
    end

    it "terminates the wallet" do
      result = terminate_service.call

      expect(result).to be_success
      expect(result.wallet).to be_terminated
    end

    it "sends a `wallet.terminated` webhook" do
      expect { terminate_service.call }.to have_enqueued_job_after_commit(SendWebhookJob).with("wallet.terminated", Wallet)
    end

    context "when the customer has another active wallet" do
      before { create(:wallet, customer:, organization:) }

      it "flags the customer for ongoing balance refresh" do
        expect { terminate_service.call }.to change { customer.reload.awaiting_wallet_refresh }.from(false).to(true)
      end
    end

    context "when terminating the customer's last active wallet" do
      it "does not raise and leaves the flag untouched" do
        expect { terminate_service.call }.not_to change { customer.reload.awaiting_wallet_refresh }
        expect(customer.reload.awaiting_wallet_refresh).to be(false)
      end
    end

    context "when wallet has recurring transaction rules" do
      let(:recurring_transaction_rule) { create(:recurring_transaction_rule, wallet:) }
      let(:another_rule) { create(:recurring_transaction_rule, wallet:) }

      before do
        recurring_transaction_rule
        another_rule
      end

      it "terminates all associated recurring transaction rules" do
        result = terminate_service.call
        expect(result).to be_success
        expect(result.wallet.recurring_transaction_rules.count).to be(2)
        expect(result.wallet.recurring_transaction_rules.terminated.count).to be(2)
        expect(result.wallet.recurring_transaction_rules.active.count).to be(0)
      end
    end

    context "when the wallet has top-ups waiting for their payment" do
      let(:gated_top_up) do
        create(:wallet_transaction, wallet:, organization:, status: :pending, settled_at: nil,
          transaction_status: :purchased, invoice_requires_successful_payment: true)
      end
      let(:ungated_top_up) do
        create(:wallet_transaction, wallet:, organization:, status: :pending, settled_at: nil,
          transaction_status: :purchased, invoice_requires_successful_payment: false)
      end
      let(:settled_top_up) do
        create(:wallet_transaction, wallet:, organization:, transaction_status: :purchased,
          invoice_requires_successful_payment: true)
      end

      before do
        gated_top_up
        ungated_top_up
        settled_top_up
      end

      it "expires the top-up gated on its payment after the commit" do
        expect { terminate_service.call }
          .to have_enqueued_job_after_commit(WalletTransactions::ExpirePendingJob).with(gated_top_up)
      end

      it "leaves the other top-ups alone" do
        expect { terminate_service.call }
          .to not_have_enqueued_job(WalletTransactions::ExpirePendingJob).with(ungated_top_up)
          .and not_have_enqueued_job(WalletTransactions::ExpirePendingJob).with(settled_top_up)
      end
    end

    context "when wallet is already terminated" do
      before { wallet.mark_as_terminated! }

      it "does not impact the wallet" do
        wallet.reload
        terminated_at = wallet.terminated_at
        result = terminate_service.call

        expect(result).to be_success
        expect(result.wallet).to be_terminated
        expect(result.wallet.terminated_at).to eq(terminated_at)
      end

      it "does not send the `wallet.terminated` webhook" do
        expect { terminate_service.call }.not_to have_enqueued_job(SendWebhookJob)
      end

      it "does not flag the customer for ongoing balance refresh" do
        expect { terminate_service.call }.not_to change { customer.reload.awaiting_wallet_refresh }
      end

      it "does not expire its pending top-ups again" do
        create(:wallet_transaction, wallet:, organization:, status: :pending, settled_at: nil,
          transaction_status: :purchased, invoice_requires_successful_payment: true)

        expect { terminate_service.call }.not_to have_enqueued_job(WalletTransactions::ExpirePendingJob)
      end
    end
  end
end
