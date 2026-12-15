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

    context "with top_prio_wallet_stamping on" do
      let(:organization) { create(:organization, feature_flags: ["top_prio_wallet_stamping"]) }
      let(:customer) { create(:customer, organization:, top_wallet_code: "wallet_a") }
      let(:wallet) { create(:wallet, customer:, organization:, code: "wallet_a", priority: 1, ongoing_balance_cents: 100) }

      it "clears the top wallet code when terminating the last wallet" do
        terminate_service.call

        expect(customer.reload.top_wallet_code).to be_nil
      end

      it "moves the top wallet code to the next wallet" do
        create(:wallet, customer:, organization:, code: "wallet_b", priority: 2, ongoing_balance_cents: 100)

        terminate_service.call

        expect(customer.reload.top_wallet_code).to eq("wallet_b")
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
    end
  end
end
