# frozen_string_literal: true

require "rails_helper"

RSpec.describe Credits::AllocatePrepaidCreditsByWalletsService do
  before_all do
    create_default(:organization)
    create_default(:plan)
  end

  let(:invoice) do
    create(
      :invoice,
      customer:,
      currency: "EUR",
      taxes_amount_cents:,
      total_amount_cents: amount_cents
    )
  end
  let(:subscription) { create(:subscription, customer:) }
  let(:fee) {
    create(:charge_fee, invoice:, subscription:,
      amount_cents: fee_amount_cents, precise_amount_cents: fee_amount_cents,
      taxes_precise_amount_cents: 0)
  }
  let(:amount_cents) { 100 }
  let(:taxes_amount_cents) { 0 }
  let(:fee_amount_cents) { 100 }

  let(:normal_wallet) do
    create(:wallet, :with_inbound_transaction, name: "normal", customer:, balance_cents: 1000, credits_balance: 10.0)
  end

  let(:priority_wallet) do
    create(:wallet, :with_inbound_transaction, name: "priority", customer:, balance_cents: 1000, credits_balance: 10.0, priority: 49)
  end

  let(:limited_charge_wallet) do
    create(:wallet, :with_inbound_transaction, name: "limited charge", customer:, balance_cents: 1000, credits_balance: 10.0, allowed_fee_types: %w[charge])
  end

  let(:priority_limited_charge_wallet) do
    create(:wallet, :with_inbound_transaction, name: "priority limited charge", customer:, balance_cents: 1000, credits_balance: 10.0, priority: 49, allowed_fee_types: %w[charge])
  end

  let(:limited_subscription_wallet) do
    create(:wallet, :with_inbound_transaction, name: "limited subscription", customer:, balance_cents: 1000, credits_balance: 10.0, allowed_fee_types: %w[subscription])
  end

  let(:priority_limited_subscription_wallet) do
    create(:wallet, :with_inbound_transaction, name: "priority limited subscription", customer:, balance_cents: 1000, credits_balance: 10.0, priority: 49, allowed_fee_types: %w[subscription])
  end
  let(:wallets) do
    [
      normal_wallet,
      priority_wallet,
      limited_charge_wallet,
      priority_limited_charge_wallet,
      limited_subscription_wallet,
      priority_limited_subscription_wallet
    ]
  end

  let_it_be(:customer) { create_default(:customer) }

  before do
    wallets
    fee
    subscription
  end

  describe "#call" do
    subject(:result) { described_class.call(invoice:) }

    it "returns the calculated allocation as wallet_transactions hash" do
      expect(result).to be_success
      expect(result.wallet_transactions).to eq({priority_wallet => 100})
    end

    it "does not persist anything or take side-effects" do
      allow(Customers::LockService).to receive(:call)
      allow(Wallets::Balance::DecreaseService).to receive(:call)
      allow(WalletTransactions::TrackConsumptionService).to receive(:call!)

      expect { subject }.not_to change(WalletTransaction, :count)
      expect(SendWebhookJob).not_to have_been_enqueued

      expect(Customers::LockService).not_to have_received(:call)
      expect(Wallets::Balance::DecreaseService).not_to have_received(:call)
      expect(WalletTransactions::TrackConsumptionService).not_to have_received(:call!)
      expect(priority_wallet.reload.balance_cents).to eq(1000)
    end

    context "when the invoice was issued for the expiration of a wallet" do
      let(:invoice) do
        create(
          :invoice,
          customer:,
          currency: "EUR",
          invoice_type: :progressive_billing,
          progressive_billing_trigger: :wallet_expiration,
          taxes_amount_cents:,
          total_amount_cents: amount_cents
        )
      end
      let(:wallets) { [normal_wallet, priority_wallet] }

      before { create(:applied_wallet_expiration, invoice:, wallet: normal_wallet) }

      it "spends the expiring wallet before the wallets with a higher priority" do
        expect(result.wallet_transactions).to eq({normal_wallet => 100})
      end
    end

    context "when an expired wallet still has an unsettled expiration invoice" do
      let(:wallets) { [normal_wallet, priority_wallet] }

      before do
        priority_wallet.update!(expiration_at: 1.hour.ago)
        create(:applied_wallet_expiration, wallet: priority_wallet, invoice: create(:invoice, customer:, status: :failed))
      end

      it "keeps that wallet for its expiration invoice" do
        expect(result.wallet_transactions).to eq({normal_wallet => 100})
      end

      context "when the invoice is an expiration invoice of that wallet" do
        let(:invoice) do
          create(
            :invoice,
            customer:,
            currency: "EUR",
            invoice_type: :progressive_billing,
            progressive_billing_trigger: :wallet_expiration,
            taxes_amount_cents:,
            total_amount_cents: amount_cents
          )
        end

        before { create(:applied_wallet_expiration, invoice:, wallet: priority_wallet) }

        it "spends that wallet" do
          expect(result.wallet_transactions).to eq({priority_wallet => 100})
        end
      end
    end

    context "when customer has no applicable wallets" do
      let(:wallets) { [] }

      it "returns success with an empty hash" do
        expect(result).to be_success
        expect(result.wallet_transactions).to eq({})
      end
    end

    describe "billable metric amounts" do
      let(:billable_metric_id) { fee.charge.billable_metric_id }

      it "records what each wallet paid for each billable metric" do
        expect(result.billable_metric_amounts).to eq({priority_wallet => {subscription.id => {billable_metric_id => 100}}})
      end

      context "when the first wallet runs out" do
        let(:amount_cents) { 1500 }
        let(:fee_amount_cents) { 1500 }

        it "records each wallet's part of the billable metric" do
          expect(result.billable_metric_amounts).to eq({
            priority_wallet => {subscription.id => {billable_metric_id => 1000}},
            priority_limited_charge_wallet => {subscription.id => {billable_metric_id => 500}}
          })
        end
      end

      context "with a subscription fee on the invoice" do
        let(:wallets) { [priority_wallet] }
        let(:amount_cents) { 110 }
        let(:taxes_amount_cents) { 10 }
        let(:fee) { create(:charge_fee, invoice:, subscription:, amount_cents: 40, precise_amount_cents: 40, taxes_precise_amount_cents: 4) }

        before { create(:fee, invoice:, subscription:, amount_cents: 60, precise_amount_cents: 60, taxes_precise_amount_cents: 6) }

        it "records only the charge usage, without its tax, which is what usage is attributed from" do
          expect(result.wallet_transactions).to eq({priority_wallet => 110})
          expect(result.billable_metric_amounts).to eq({priority_wallet => {subscription.id => {billable_metric_id => 40}}})
        end
      end

      context "when a fee cap carries a fraction of a cent" do
        let(:wallets) { [priority_wallet] }
        let(:amount_cents) { 50 }
        let(:fee) do
          create(:charge_fee, invoice:, subscription:, amount_cents: 44, precise_amount_cents: 44,
            taxes_precise_amount_cents: 0, precise_credit_notes_amount_cents: 0.6)
        end

        it "records whole cents, rounded the way the wallet transaction is" do
          expect(result.billable_metric_amounts).to eq({priority_wallet => {subscription.id => {billable_metric_id => 43}}})
        end
      end

      context "when several billable metrics each carry half a cent" do
        let(:wallets) { [priority_wallet] }
        let(:amount_cents) { 40 }
        let(:fee) do
          create(:charge_fee, invoice:, subscription:, amount_cents: 21, precise_amount_cents: 21,
            taxes_precise_amount_cents: 0, precise_credit_notes_amount_cents: 0.5)
        end
        let(:other_fee) do
          create(:charge_fee, invoice:, subscription:, amount_cents: 11, precise_amount_cents: 11,
            taxes_precise_amount_cents: 0, precise_credit_notes_amount_cents: 0.5)
        end

        before { other_fee }

        it "never records more than the wallet transaction" do
          expect(result.wallet_transactions).to eq({priority_wallet => 31}) # round(20.5 + 10.5)
          expect(result.billable_metric_amounts[priority_wallet]).to eq({
            subscription.id => {billable_metric_id => 21, other_fee.charge.billable_metric_id => 10}
          })
        end
      end

      context "when a wallet that rounds down paid less than a cent for its last fee" do
        let(:wallets) { [priority_limited_charge_wallet, normal_wallet] }
        let(:amount_cents) { 1098 }
        let(:fee) do
          create(:charge_fee, invoice:, subscription:, amount_cents: 1000, precise_amount_cents: 1000,
            taxes_precise_amount_cents: 0, precise_coupons_amount_cents: 1.4)
        end
        let(:small_fee) do
          create(:charge_fee, invoice:, subscription:, amount_cents: 1, precise_amount_cents: 1,
            taxes_precise_amount_cents: 0, precise_coupons_amount_cents: 0.8)
        end

        before do
          small_fee
          create(:fee, invoice:, subscription:, amount_cents: 100, precise_amount_cents: 100, taxes_precise_amount_cents: 0)
        end

        it "takes the removed fraction from its fees without recording a negative amount" do
          expect(result.wallet_transactions).to eq({
            priority_limited_charge_wallet => 998, # 998.6 + 0.2 = 998.8, floored so it stays within its fees
            normal_wallet => 100 # round(998.8 + 99.2) - 998: its share, capped by the invoice, plus the 0.8 cent left over
          })
          expect(result.billable_metric_amounts).to eq({
            priority_limited_charge_wallet => {
              subscription.id => {
                billable_metric_id => 998, # 998.6 - (0.8 - 0.2)
                small_fee.charge.billable_metric_id => 0 # 0.2 - 0.2
              }
            },
            normal_wallet => {}
          })
        end
      end

      context "when two subscriptions on the invoice share the billable metric" do
        let(:wallets) { [priority_wallet] }
        let(:amount_cents) { 400 }
        let(:other_subscription) { create(:subscription, customer:) }
        let(:fee) { create(:charge_fee, invoice:, subscription:, amount_cents: 300, precise_amount_cents: 300, taxes_precise_amount_cents: 0) }

        before do
          create(:charge_fee, invoice:, subscription: other_subscription, charge: fee.charge, amount_cents: 100,
            precise_amount_cents: 100, taxes_precise_amount_cents: 0)
        end

        it "splits what the wallet paid between them by their fees" do
          expect(result.billable_metric_amounts).to eq({
            priority_wallet => {
              subscription.id => {billable_metric_id => 300},
              other_subscription.id => {billable_metric_id => 100}
            }
          })
        end
      end

      context "when subscriptions sharing the billable metric are taxed differently" do
        let(:wallets) { [priority_wallet] }
        let(:amount_cents) { 300 }
        let(:taxes_amount_cents) { 100 }
        let(:other_subscription) { create(:subscription, customer:) }
        let(:fee) { create(:charge_fee, invoice:, subscription:, amount_cents: 100, precise_amount_cents: 100, taxes_precise_amount_cents: 0) }

        before do
          create(:charge_fee, invoice:, subscription: other_subscription, charge: fee.charge, amount_cents: 100,
            precise_amount_cents: 100, taxes_amount_cents: 100, taxes_precise_amount_cents: 100)
        end

        it "removes each subscription's own tax" do
          expect(result.billable_metric_amounts).to eq({
            priority_wallet => {
              subscription.id => {billable_metric_id => 100},
              other_subscription.id => {billable_metric_id => 100}
            }
          })
        end
      end

      context "when the fee targets a wallet" do
        around { |test| lago_premium! { test.run } }

        let(:organization) { create(:organization, premium_integrations: ["events_targeting_wallets"]) }
        let(:customer) { create(:customer, organization:) }
        let(:target_wallet) { create(:wallet, :with_inbound_transaction, customer:, code: "target", balance_cents: 1000, credits_balance: 10.0) }
        let(:wallets) { [priority_wallet, target_wallet] }
        let(:charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
        let(:fee) do
          create(:charge_fee, invoice:, subscription:, charge:, amount_cents: 100, precise_amount_cents: 100,
            taxes_precise_amount_cents: 0, grouped_by: {"target_wallet_code" => "target"})
        end

        it "records it on the targeted wallet, ahead of priority, apart from untargeted usage" do
          expect(result.billable_metric_amounts).to eq({target_wallet => {subscription.id => {"#{billable_metric_id}/target" => 100}}})
        end
      end
    end

    context "when priority wallet credits are less than invoice amount" do
      let(:amount_cents) { 1500 }
      let(:fee_amount_cents) { 1500 }

      it "drains priority wallets first, then lower-priority wallets" do
        expect(result).to be_success
        expect(result.wallet_transactions).to eq({
          priority_wallet => 1000,
          priority_limited_charge_wallet => 500
        })
      end
    end

    context "with fee type limitations" do
      let(:subscription_fees) { [fee, fee2] }
      let(:amount_cents) { 110 }
      let(:taxes_amount_cents) { 10 }
      let(:fee) { create(:fee, invoice:, subscription:, amount_cents: 60, precise_amount_cents: 60, taxes_precise_amount_cents: 6) }
      let(:fee2) { create(:charge_fee, invoice:, subscription:, amount_cents: 40, precise_amount_cents: 40, taxes_precise_amount_cents: 4) }

      before { subscription_fees }

      it "applies a single unrestricted wallet against the full invoice" do
        expect(result).to be_success
        expect(result.wallet_transactions).to eq({priority_wallet => 110})
      end

      context "when wallet credits are less than invoice amount" do
        let(:amount_cents) { 5150 }
        let(:taxes_amount_cents) { 150 }
        let(:fee) { create(:fee, invoice:, subscription:, amount_cents: 3500, precise_amount_cents: 3500, taxes_precise_amount_cents: 100) }
        let(:fee2) { create(:charge_fee, invoice:, subscription:, amount_cents: 1500, precise_amount_cents: 1500, taxes_precise_amount_cents: 50) }

        it "splits across all wallets honoring fee_type restrictions" do
          expect(result).to be_success
          expect(result.wallet_transactions).to eq({
            priority_wallet => 1000,
            priority_limited_charge_wallet => 1000,
            priority_limited_subscription_wallet => 1000,
            normal_wallet => 1000,
            limited_charge_wallet => 550,
            limited_subscription_wallet => 600
          })
        end
      end
    end

    context "with billable metric limitations" do
      let(:limited_bm_wallet) do
        create(:wallet, :with_inbound_transaction, name: "limited bm wallet", customer:, balance_cents: 1000, credits_balance: 10.0)
      end
      let(:priority_limited_bm_wallet) do
        create(:wallet, :with_inbound_transaction, name: "priority limited bm wallet", customer:, balance_cents: 1000, credits_balance: 10.0, priority: 49)
      end
      let(:wallets) do
        [
          normal_wallet,
          limited_subscription_wallet,
          priority_limited_subscription_wallet,
          limited_bm_wallet,
          priority_limited_bm_wallet,
          priority_limited_charge_wallet,
          priority_wallet,
          limited_charge_wallet
        ]
      end
      let(:subscription_fees) { [fee, fee2] }
      let(:amount_cents) { 110 }
      let(:taxes_amount_cents) { 10 }
      let(:fee) { create(:fee, invoice:, subscription:, amount_cents: 60, precise_amount_cents: 60, taxes_precise_amount_cents: 6) }
      let(:fee2) { create(:charge_fee, invoice:, subscription:, amount_cents: 40, precise_amount_cents: 40, taxes_precise_amount_cents: 4, charge:) }
      let(:charge) { create(:standard_charge, organization: wallets.first.organization, billable_metric:) }
      let(:billable_metric) { create(:billable_metric, organization: wallets.first.organization) }

      before do
        subscription_fees
        create(:wallet_target, wallet: limited_bm_wallet, billable_metric:)
        create(:wallet_target, wallet: priority_limited_bm_wallet, billable_metric:)
      end

      it "honors wallet_targets, splitting consumption per fee key" do
        expect(result).to be_success
        expect(result.wallet_transactions).to eq({
          priority_limited_subscription_wallet => 66,
          priority_limited_bm_wallet => 44
        })
      end

      context "when precise fees have decimals and is not matching invoice.total_amount_cents" do
        # invoice.total_amount_cents is 114
        let(:amount_cents) { 114.4 }
        let(:subscription_fees) { [fee2] }

        let(:fee2) do
          create(
            :charge_fee,
            invoice:,
            subscription:,
            amount_cents: 44,
            precise_amount_cents: 44,
            taxes_precise_amount_cents: 4.4,
            charge:
          )
        end

        it "rounds the decimals" do
          expect(result).to be_success
          expect(result.wallet_transactions.values.sum).to eq(114)
        end
      end
    end

    context "when limited wallets share fees carrying a fraction of a cent of coupon" do
      let(:fee) { nil }
      let(:billable_metrics) { create_list(:billable_metric, fee_count, organization: customer.organization) }
      let(:charge_fees) do
        billable_metrics.map do |billable_metric|
          charge = create(:standard_charge, organization: customer.organization, billable_metric:)
          create(:charge_fee, invoice:, subscription:, charge:, amount_cents: 1000, precise_amount_cents: 1000,
            taxes_precise_amount_cents: 0, precise_coupons_amount_cents: coupon_share)
        end
      end
      let(:limited_wallets) do
        billable_metrics.first(limited_wallet_count).each_with_index.map do |billable_metric, index|
          balance_cents = limited_balance_cents.fetch(index, 10_000)
          wallet = create(:wallet, :with_inbound_transaction, name: "limited #{index}", customer:,
            balance_cents:, credits_balance: balance_cents / 100.0, priority: index + 1)
          create(:wallet_target, wallet:, billable_metric:)
          wallet
        end
      end
      let(:unlimited_wallet) do
        create(:wallet, :with_inbound_transaction, name: "unlimited", customer:, balance_cents: unlimited_balance_cents,
          credits_balance: unlimited_balance_cents / 100.0, priority: 10)
      end
      let(:limited_balance_cents) { {} }
      let(:unlimited_balance_cents) { 10_000 }
      let(:wallets) { [limited_wallets, unlimited_wallet] }

      before { charge_fees }

      context "with three fees, two wallets limited to one each and an unlimited wallet" do
        let(:fee_count) { 3 }
        let(:limited_wallet_count) { 2 }
        let(:coupon_share) { BigDecimal("0.66667") }
        let(:amount_cents) { 2998 } # 3 x 1000 - 2 cents of coupon

        it "pays the invoice total in whole cents" do
          expect(result.wallet_transactions).to eq({
            limited_wallets.first => 999, # round(1000 - 0.66667)
            limited_wallets.second => 999, # floor(2 x 999.33333) - 999, as round would go above its fee
            unlimited_wallet => 1000 # 2998 - 1998, the last wallet takes the difference
          })
        end
      end

      context "with two fees carrying half a cent, one wallet limited to the first" do
        let(:fee_count) { 2 }
        let(:limited_wallet_count) { 1 }
        let(:coupon_share) { 1.5 }
        let(:amount_cents) { 1997 } # 2 x 1000 - 3 cents of coupon

        it "keeps the limited wallet within its fee and pays the invoice total" do
          expect(result.wallet_transactions).to eq({
            limited_wallets.first => 998, # floor(1000 - 1.5), as round would go above its 998.5-cent fee
            unlimited_wallet => 999 # round(998.5 + 998.5) - 998
          })
          result.billable_metric_amounts.each do |wallet, amounts|
            expect(amounts.values.flat_map(&:values).sum).to be <= result.wallet_transactions[wallet]
          end
          expect(result.billable_metric_amounts).to eq({
            limited_wallets.first => {subscription.id => {billable_metrics.first.id => 998}},
            unlimited_wallet => {subscription.id => {billable_metrics.second.id => 999}}
          })
        end

        context "when the unlimited wallet cannot pay the cent the limited wallet would leave" do
          let(:unlimited_balance_cents) { 998 }

          it "rounds the limited wallet up, as no later wallet can take the cent" do
            expect(result.wallet_transactions).to eq({
              limited_wallets.first => 999, # round(998.5), the unlimited wallet has no credit left after its share
              unlimited_wallet => 998 # its balance: round(998.5 + 998) - 999
            })
          end
        end

        context "when the unlimited wallet has half a cent of room above its share" do
          let(:unlimited_balance_cents) { 999 }

          it "floors the limited wallet, as the unlimited wallet can pay the cent it leaves" do
            expect(result.wallet_transactions).to eq({
              limited_wallets.first => 998, # floor(998.5)
              unlimited_wallet => 999 # round(998.5 + 998.5) - 998, within its 999 balance
            })
          end
        end

        context "when the unlimited wallet has a cent and a half of room above its share" do
          let(:unlimited_balance_cents) { 1000 }

          it "floors the limited wallet, as the unlimited wallet can pay the cent it leaves" do
            expect(result.wallet_transactions).to eq({
              limited_wallets.first => 998, # floor(998.5)
              unlimited_wallet => 999 # round(998.5 + 998.5) - 998
            })
          end
        end
      end

      context "with three fees carrying half a cent, wallets limited to the first two and an unlimited wallet" do
        let(:fee_count) { 3 }
        let(:limited_wallet_count) { 2 }
        let(:coupon_share) { 1.5 }
        let(:amount_cents) { 2995 } # 3 x 998.5, with the invoice total set below 2995.5 so the fee shares are not reconciled up
        let(:limited_balance_cents) { {1 => 998} } # the second limited wallet cannot pay all of its 998.5-cent fee

        context "when a middle later wallet is capped but a wallet after it can pay the cent" do
          it "floors the first limited wallet, as the unlimited wallet pays the cent it leaves" do
            expect(result.wallet_transactions).to eq({
              limited_wallets.first => 998, # floor(998.5), as round would go above its 998.5-cent fee
              limited_wallets.second => 998, # its balance, below round(998.5 + 998) - 998 = 999
              unlimited_wallet => 999 # 2995 - 1996, the cent the first limited wallet left
            })
          end
        end

        context "when the wallet after the capped one cannot pay the cent either" do
          let(:unlimited_balance_cents) { 998 }

          it "rounds the first limited wallet up, as no later wallet can take the cent" do
            expect(result.wallet_transactions).to eq({
              limited_wallets.first => 999, # round(998.5), flooring would leave 2994 paid
              limited_wallets.second => 998, # its balance: round(998.5 + 998) - 999
              unlimited_wallet => 998 # its balance: round(998.5 + 998 + 998) - 1997
            })
          end
        end
      end

      context "with four fees carrying half a cent and four wallets limited to one each" do
        let(:fee_count) { 4 }
        let(:limited_wallet_count) { 4 }
        let(:coupon_share) { 1.5 }
        let(:amount_cents) { 3994 } # 4 x 1000 - 6 cents of coupon

        it "pays the invoice total, none more than one cent above its fee" do
          expect(result.wallet_transactions).to eq({
            limited_wallets.first => 999, # round(998.5): flooring would only move the half cent above the second wallet's share
            limited_wallets.second => 998, # round(2 x 998.5) - 999
            limited_wallets.third => 999, # round(3 x 998.5) - 1997, for the same reason as the first wallet
            limited_wallets.fourth => 998 # round(4 x 998.5) - 2996
          })
        end
      end
    end

    context "when the cent a limited wallet leaves would go to a wallet limited to a whole-cent fee" do
      let(:fee) { nil }
      let(:amount_cents) { 2501 } # 1001 - 0.4 coupon + 1500
      let(:metric_a) { create(:billable_metric, organization: customer.organization) }
      let(:metric_b) { create(:billable_metric, organization: customer.organization) }
      let(:wallet_a) do
        create(:wallet, :with_inbound_transaction, name: "a", customer:, balance_cents: 10_000, credits_balance: 100.0, priority: 1)
      end
      let(:wallet_b) do
        create(:wallet, :with_inbound_transaction, name: "b", customer:, balance_cents: 10_000, credits_balance: 100.0, priority: 2)
      end
      let(:wallets) { [wallet_a, wallet_b] }

      before do
        create(:wallet_target, wallet: wallet_a, billable_metric: metric_a)
        create(:wallet_target, wallet: wallet_b, billable_metric: metric_b)
        create(:charge_fee, invoice:, subscription:, charge: create(:standard_charge, organization: customer.organization, billable_metric: metric_a),
          amount_cents: 1001, precise_amount_cents: 1001, taxes_precise_amount_cents: 0, precise_coupons_amount_cents: 0.4)
        create(:charge_fee, invoice:, subscription:, charge: create(:standard_charge, organization: customer.organization, billable_metric: metric_b),
          amount_cents: 1500, precise_amount_cents: 1500, taxes_precise_amount_cents: 0)
      end

      it "keeps the wallet limited to the whole-cent fee within it" do
        expect(result.wallet_transactions).to eq({
          wallet_a => 1001, # round(1000.6): flooring would put 0.6 above wallet_b's 1500.4 share instead of 0.4 above wallet_a's
          wallet_b => 1500 # 2501 - 1001
        })
      end

      context "when an unlimited wallet comes after them" do
        let(:amount_cents) { 4000 } # 1001 - 0.4 coupon + 1500 + 1500, with the invoice total set below 4000.6 so the fee shares are not reconciled up
        let(:wallet_c) do
          create(:wallet, :with_inbound_transaction, name: "c", customer:, balance_cents: 10_000, credits_balance: 100.0, priority: 3)
        end
        let(:wallets) { [wallet_a, wallet_b, wallet_c] }

        before do
          create(:fee, invoice:, subscription:, amount_cents: 1500, precise_amount_cents: 1500, taxes_precise_amount_cents: 0)
        end

        it "floors both limited wallets, as the unlimited wallet takes the cent" do
          expect(result.wallet_transactions).to eq({
            wallet_a => 1000, # floor(1000.6)
            wallet_b => 1500, # floor(1000.6 + 1500) - 1000, as round would go above its 1500-cent fee
            wallet_c => 1500 # 4000 - 2500, for its 1499.4 share
          })
        end
      end
    end

    context "when the cent a wallet leaves would go to a wallet that does not apply to its targeted fee" do
      around { |test| lago_premium! { test.run } }

      let(:organization) { create(:organization, premium_integrations: ["events_targeting_wallets"]) }
      let(:customer) { create(:customer, organization:) }
      let(:fee) { nil }
      let(:amount_cents) { 2501 } # 1001 - 0.4 coupon + 1500
      let(:target_wallet) do
        create(:wallet, :with_inbound_transaction, customer:, code: "target", balance_cents: 10_000, credits_balance: 100.0,
          priority: 1, allowed_fee_types: %w[subscription])
      end
      let(:unlimited_wallet) do
        create(:wallet, :with_inbound_transaction, customer:, balance_cents: 10_000, credits_balance: 100.0, priority: 2)
      end
      let(:wallets) { [target_wallet, unlimited_wallet] }

      before do
        create(:charge_fee, invoice:, subscription:, charge: create(:standard_charge, organization:, accepts_target_wallet: true),
          amount_cents: 1001, precise_amount_cents: 1001, taxes_precise_amount_cents: 0, precise_coupons_amount_cents: 0.4,
          grouped_by: {"target_wallet_code" => "target"})
        create(:charge_fee, invoice:, subscription:, charge: create(:standard_charge, organization:),
          amount_cents: 1500, precise_amount_cents: 1500, taxes_precise_amount_cents: 0)
      end

      it "keeps the unlimited wallet within the fees it applies to" do
        expect(result.wallet_transactions).to eq({
          target_wallet => 1001, # round(1000.6): only the targeted wallet can pay its fee, so flooring would put 0.6 above the 1500.4 share of the unlimited wallet
          unlimited_wallet => 1500 # 2501 - 1001
        })
      end

      context "when both wallets would go half a cent above their share" do
        let(:amount_cents) { 1997 } # 2 x 1000 - 3 cents of coupon

        before do
          Fee.where(invoice:).find_each { it.update!(amount_cents: 1000, precise_amount_cents: 1000, precise_coupons_amount_cents: 1.5) }
        end

        it "keeps the cent with the targeted wallet" do
          expect(result.wallet_transactions).to eq({
            target_wallet => 999, # round(998.5): flooring would only move the half cent above the unlimited wallet's share
            unlimited_wallet => 998 # 1997 - 999
          })
        end
      end
    end

    context "when a later wallet pays the same with either rounding of an earlier one" do
      let(:fee) { nil }
      let(:amount_cents) { 3838 } # 1002 + 1018 + 1009 + 1011, less a 5% coupon
      let(:billable_metrics) { create_list(:billable_metric, 4, organization: customer.organization) }
      let(:wallets) do
        Array.new(4) do |index|
          create(:wallet, :with_inbound_transaction, name: "wallet #{index}", customer:, balance_cents: 10_000,
            credits_balance: 100.0, priority: index + 1)
        end
      end

      before do
        billable_metrics.zip([1002, 1018, 1009, 1011]).each do |billable_metric, fee_amount|
          charge = create(:standard_charge, organization: customer.organization, billable_metric:)
          create(:charge_fee, invoice:, subscription:, charge:, amount_cents: fee_amount, precise_amount_cents: fee_amount,
            taxes_precise_amount_cents: 0, precise_coupons_amount_cents: fee_amount * BigDecimal("0.05"))
        end
        wallets.each_with_index { |wallet, index| create(:wallet_target, wallet:, billable_metric: billable_metrics[index]) }
        create(:wallet_target, wallet: wallets.second, billable_metric: billable_metrics.first)
      end

      it "floors the first wallet, as the second wallet also applies to its fee" do
        expect(result.wallet_transactions).to eq({
          wallets.first => 951, # floor(951.90)
          wallets.second => 968, # round(951.90 + 967.10) - 951
          wallets.third => 959, # round(2877.55) - 1919, the same with either rounding of the first wallet
          wallets.fourth => 960 # 3838 - 2878
        })
      end
    end

    context "when a later wallet applies to only some of the fees of an earlier one" do
      let(:fee) { nil }
      let(:amount_cents) { 3697 } # 1700 + 998.5 + 998.5
      let(:fee_amounts) { [1700, 999, 999] }
      let(:coupon_amounts) { [0, 0.5, 0.5] }
      let(:billable_metrics) { create_list(:billable_metric, 3, organization: customer.organization) }
      let(:wallets) do
        Array.new(2) do |index|
          create(:wallet, :with_inbound_transaction, name: "wallet #{index}", customer:, balance_cents: 10_000,
            credits_balance: 100.0, priority: index + 1)
        end
      end

      before do
        billable_metrics.zip(fee_amounts, coupon_amounts).each do |billable_metric, fee_amount, coupon_amount|
          charge = create(:standard_charge, organization: customer.organization, billable_metric:)
          create(:charge_fee, invoice:, subscription:, charge:, amount_cents: fee_amount, precise_amount_cents: fee_amount,
            taxes_precise_amount_cents: 0, precise_coupons_amount_cents: coupon_amount)
        end
        billable_metrics.first(2).each { create(:wallet_target, wallet: wallets.first, billable_metric: it) }
        billable_metrics.last(2).each { create(:wallet_target, wallet: wallets.second, billable_metric: it) }
      end

      it "floors the first wallet, as the second wallet can pay what it leaves of the shared fee" do
        expect(result.wallet_transactions).to eq({
          wallets.first => 2698, # floor(1700 + 998.5)
          wallets.second => 999 # 3697 - 2698
        })
      end

      context "when the shared fee is smaller than what the first wallet would leave" do
        let(:amount_cents) { 1997 } # 998.2 + 0.3 + 998.5
        let(:fee_amounts) { [999, 1, 999] }
        let(:coupon_amounts) { [0.8, 0.7, 0.5] }

        it "keeps the cent with the first wallet" do
          expect(result.wallet_transactions).to eq({
            wallets.first => 999, # round(998.2 + 0.3): flooring would leave 0.5, above the 0.3 of the shared fee
            wallets.second => 998 # 1997 - 999
          })
        end
      end
    end

    context "when the coupon shares of a limited wallet's fees add up to a whole cent" do
      let(:fee) { nil }
      let(:amount_cents) { 3998 } # 4 x 1000 - 2 cents of coupon on the first three fees
      let(:billable_metrics) { create_list(:billable_metric, 4, organization: customer.organization) }
      let(:limited_wallet) do
        create(:wallet, :with_inbound_transaction, name: "limited", customer:, balance_cents: 10_000,
          credits_balance: 100.0, priority: 1)
      end
      let(:unlimited_wallet) do
        create(:wallet, :with_inbound_transaction, name: "unlimited", customer:, balance_cents: 10_000,
          credits_balance: 100.0, priority: 2)
      end
      let(:wallets) { [limited_wallet, unlimited_wallet] }

      before do
        billable_metrics.each_with_index do |billable_metric, index|
          charge = create(:standard_charge, organization: customer.organization, billable_metric:)
          create(:charge_fee, invoice:, subscription:, charge:, amount_cents: 1000, precise_amount_cents: 1000,
            taxes_precise_amount_cents: 0, precise_coupons_amount_cents: (index < 3) ? BigDecimal("0.66667") : 0)
        end
        billable_metrics.first(3).each { create(:wallet_target, wallet: limited_wallet, billable_metric: it) }
      end

      it "does not floor the limited wallet for the coupon's last decimal" do
        expect(result.wallet_transactions).to eq({
          limited_wallet => 2998, # 3 x 999.33333 is 2997.99999, a whole cent of fees once the coupon's 2 cents are removed
          unlimited_wallet => 1000 # the fee it alone applies to
        })
      end
    end

    context "when a later wallet's share of a fee rounds to nothing" do
      let(:fee) { nil }
      let(:amount_cents) { 300 } # 101 - 0.7 coupon + 200, rounded down by the invoice
      let(:billable_metric) { create(:billable_metric, organization: customer.organization) }
      let(:first_wallet) do
        create(:wallet, :with_inbound_transaction, name: "first", customer:, balance_cents: 100, credits_balance: 1.0, priority: 1)
      end
      let(:second_wallet) do
        create(:wallet, :with_inbound_transaction, name: "second", customer:, balance_cents: 1000, credits_balance: 10.0, priority: 2)
      end
      let(:unlimited_wallet) do
        create(:wallet, :with_inbound_transaction, name: "unlimited", customer:, balance_cents: 1000, credits_balance: 10.0, priority: 3)
      end
      let(:wallets) { [first_wallet, second_wallet, unlimited_wallet] }

      before do
        [first_wallet, second_wallet].each { create(:wallet_target, wallet: it, billable_metric:) }
        charge = create(:standard_charge, organization: customer.organization, billable_metric:)
        create(:charge_fee, invoice:, subscription:, charge:, amount_cents: 101, precise_amount_cents: 101,
          taxes_precise_amount_cents: 0, precise_coupons_amount_cents: 0.7)
        create(:charge_fee, invoice:, subscription:, amount_cents: 200, precise_amount_cents: 200, taxes_precise_amount_cents: 0)
      end

      it "creates no transaction for that wallet" do
        expect(result.wallet_transactions).to eq({
          first_wallet => 100, # its balance
          unlimited_wallet => 200 # round(100 + 0.3 + 199.7) - 100
        })
      end
    end

    context "when wallet is limited to a fee processed last" do
      let(:fee) { nil }
      let(:amount_cents) { 680 }
      let(:taxes_amount_cents) { 80 }

      let(:wallet_limited_billable_metric) { create(:billable_metric, organization: customer.organization) }
      let(:bm_wallet) do
        create(:wallet, :with_inbound_transaction, customer:, balance_cents: 66, credits_balance: 0.66)
      end
      let(:wallets) { [bm_wallet] }

      before do
        uuid = SecureRandom.uuid
        10.times do |i|
          billable_metric = (i == 9) ? wallet_limited_billable_metric : create(:billable_metric, organization: customer.organization)
          charge = create(:standard_charge, organization: customer.organization, billable_metric: billable_metric)
          create(
            :charge_fee,
            id: "#{uuid[..-2]}#{i}",
            invoice:,
            subscription:,
            charge:,
            amount_cents: 60, precise_amount_cents: 60,
            taxes_precise_amount_cents: 8.456, taxes_amount_cents: 8
          )
        end
        create(:wallet_target, wallet: bm_wallet, billable_metric: wallet_limited_billable_metric)
      end

      it "applies credits based on fee cap, not fee processing order" do
        expect(result).to be_success
        expect(result.wallet_transactions.size).to eq(1)
        expect(result.wallet_transactions[bm_wallet]).to eq(66)
      end
    end

    context "when precise tax rounding causes fee caps to be slightly below invoice total" do
      let(:normal_wallet) do
        create(:wallet, :with_inbound_transaction, name: "normal", customer:, balance_cents: 200_000, credits_balance: 2000.0)
      end
      let(:wallets) { [normal_wallet] }
      let(:amount_cents) { 106_826 }
      let(:taxes_amount_cents) { 6826 }
      let(:fee) { nil }

      before do
        create(:charge_fee, invoice:, subscription:,
          amount_cents: 50_000, precise_amount_cents: 50_000,
          taxes_amount_cents: 3413, taxes_precise_amount_cents: BigDecimal("3412.7"))
        create(:charge_fee, invoice:, subscription:,
          amount_cents: 50_000, precise_amount_cents: 50_000,
          taxes_amount_cents: 3413, taxes_precise_amount_cents: BigDecimal("3412.7"))
      end

      it "applies the full invoice amount without a rounding gap" do
        expect(result).to be_success
        expect(result.wallet_transactions.values.sum).to eq(106_826)
      end
    end

    context "when provider taxes round up across fees in one wallet bucket" do
      let(:wallets) { [normal_wallet] }
      let(:amount_cents) { 412 }
      let(:taxes_amount_cents) { 12 }
      let(:fee) { nil }
      let(:charge) { create(:standard_charge, plan: subscription.plan) }
      let(:credited_amount) { 0 }
      let(:provider_fees) do
        create_list(:charge_fee, 4, invoice:, subscription:, charge:,
          amount_cents: 100, precise_amount_cents: 100,
          taxes_amount_cents: 3, taxes_precise_amount_cents: 2.5.to_d,
          precise_credit_notes_amount_cents: credited_amount)
      end

      before do
        provider_fees
        create(:invoice_applied_tax, invoice:, tax: nil, amount_cents: 12,
          fees_amount_cents: 400, taxable_base_amount_cents: 400)
      end

      it "covers the booked invoice total without discarding tax precision" do
        expect(result.wallet_transactions.values.sum).to eq(412)
        expect(provider_fees.sum(&:taxes_precise_amount_cents)).to eq(10)
      end

      context "with credit notes already applied" do
        let(:credited_amount) { 1 }
        let(:amount_cents) { 408 }

        it "deducts credited amounts from wallet coverage" do
          expect(result.wallet_transactions.values.sum).to eq(408)
        end
      end

      context "with a wallet restricted to subscription fees" do
        let(:wallets) { [limited_subscription_wallet] }

        it "does not fund ineligible charge fees" do
          expect(result.wallet_transactions).to eq({})
        end
      end
    end

    context "when wallet currency does not match invoice currency" do
      let(:wallets) { [eur_wallet, usd_wallet] }
      let(:eur_wallet) do
        create(:wallet, :with_inbound_transaction, name: "eur wallet", customer:, balance_cents: 1000, currency: "EUR")
      end
      let(:usd_wallet) do
        create(:wallet, :with_inbound_transaction, name: "usd wallet", customer:, balance_cents: 1000, currency: "USD")
      end

      it "only includes wallets matching the invoice currency" do
        expect(result).to be_success
        expect(result.wallet_transactions).to eq({eur_wallet => 100})
      end
    end

    context "when no wallets match the invoice currency" do
      let(:wallets) do
        [create(:wallet, name: "usd wallet", customer:, balance_cents: 1000, currency: "USD")]
      end

      it "returns success with an empty hash" do
        expect(result).to be_success
        expect(result.wallet_transactions).to eq({})
      end
    end
  end
end
