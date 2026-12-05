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

    describe "wallet stamp history" do
      let(:wallet) { create(:wallet, customer:, organization:, code: "wallet_c", priority: 1, ongoing_balance_cents: 500) }
      let(:wallet_b) { create(:wallet, customer:, organization:, code: "wallet_b", priority: 2, ongoing_balance_cents: 500) }
      let(:wallet_a) { create(:wallet, customer:, organization:, code: "wallet_a", priority: 3, ongoing_balance_cents: 0) }

      def codes
        WalletStamp.where(customer_id: customer.id).order(:created_at).pluck(:wallet_code)
      end

      before do
        wallet_a
        wallet_b
      end

      context "with the flag off" do
        it "writes no row" do
          terminate_service.call

          expect(codes).to be_empty
        end

        it "does not call the recompute" do
          allow(WalletStamps::RecomputeService).to receive(:call!)

          terminate_service.call

          expect(WalletStamps::RecomputeService).not_to have_received(:call!)
        end
      end

      context "with the flag on" do
        before do
          Organization.where(id: organization.id).update_all(feature_flags: ["top_prio_wallet_stamping"]) # rubocop:disable Rails/SkipsModelValidations
          customer.reload
          wallet.reload
        end

        it "recomputes before flagging the customer, so the stamp lock is taken before the customer row" do
          flagged_during_recompute = nil
          allow(WalletStamps::RecomputeService).to receive(:call!) do
            flagged_during_recompute = Customer.find(customer.id).awaiting_wallet_refresh
          end

          terminate_service.call

          expect(flagged_during_recompute).to be(false)
          expect(customer.reload).to be_awaiting_wallet_refresh
        end

        it "appends the row of the new top wallet without any refresh" do
          expect { terminate_service.call }.to change { codes }.from([]).to(["wallet_b"])
        end

        it "appends a nil row when the terminated wallet was the last one with credit" do
          create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_c", effective_from: 1.hour.ago)
          Wallet.where(id: wallet_b.id).update_all(ongoing_balance_cents: 0) # rubocop:disable Rails/SkipsModelValidations

          expect { terminate_service.call }.to change { codes }.from(["wallet_c"]).to(["wallet_c", nil])
        end

        it "appends nothing when the new top wallet is already the stamped one" do
          create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: 1.hour.ago)

          expect { terminate_service.call }.not_to change { codes }
        end

        it "appends a nil row when the last active wallet is terminated" do
          create(:wallet_stamp, customer:, organization:, wallet_code: "wallet_b", effective_from: 1.hour.ago)
          wallet_a.mark_as_terminated!
          wallet_b.mark_as_terminated!

          expect { terminate_service.call }.to change { codes }.from(["wallet_b"]).to(["wallet_b", nil])
        end

        it "writes no row when the wallet is already terminated" do
          wallet.mark_as_terminated!

          expect { terminate_service.call }.not_to change { codes }
        end
      end
    end
  end
end
