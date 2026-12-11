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
          expect(result.wallet_transactions[priority_wallet].round).to eq(31)
          expect(result.billable_metric_amounts[priority_wallet]).to eq({
            subscription.id => {billable_metric_id => 21, other_fee.charge.billable_metric_id => 10}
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

    describe "with the top_prio_wallet_stamping flag" do
      around { |test| lago_premium! { test.run } }

      let(:flags) { ["top_prio_wallet_stamping"] }
      let(:integrations) { ["events_targeting_wallets"] }
      let(:organization) { create(:organization, premium_integrations: integrations, feature_flags: flags, clickhouse_events_store: true) }
      let(:customer) { create(:customer, organization:) }
      let(:charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
      let(:billable_metric_id) { charge.billable_metric_id }
      let(:first_types) { [] }
      let(:target_types) { [] }
      let(:target) { "wallet-t" }
      let(:wallet_p) do
        create(:wallet, :with_inbound_transaction, customer:, code: "wallet-p", balance_cents: 1000, credits_balance: 10.0, priority: 1, allowed_fee_types: first_types)
      end
      let(:wallet_t) do
        create(:wallet, :with_inbound_transaction, customer:, code: "wallet-t", balance_cents: 1000, credits_balance: 10.0, priority: 2, allowed_fee_types: target_types)
      end
      let(:wallet_u) do
        create(:wallet, :with_inbound_transaction, customer:, code: "wallet-u", balance_cents: 1000, credits_balance: 10.0, priority: 3)
      end
      let(:wallets) { [wallet_p, wallet_t, wallet_u] }
      let(:amount_cents) { 600 }
      let(:fee_amount_cents) { amount_cents }
      let(:fee) do
        create(:charge_fee, invoice:, subscription:, charge:, amount_cents: fee_amount_cents, precise_amount_cents: fee_amount_cents,
          taxes_precise_amount_cents: 0, grouped_by: {"target_wallet_code" => target})
      end

      context "when the target wallet can pay the whole fee" do
        it "pays from the target, not from the higher-priority wallet" do
          expect(result.wallet_transactions).to eq({wallet_t => 600})
        end
      end

      context "when the target wallet cannot pay the whole fee" do
        let(:amount_cents) { 1500 }

        it "falls through to the other wallets in priority order" do
          expect(result.wallet_transactions).to eq({wallet_p => 500, wallet_t => 1000})
        end
      end

      context "when no active wallet has the target code" do
        let(:target) { "ghost" }

        it "allocates the fee as an untargeted fee" do
          expect(result.wallet_transactions).to eq({wallet_p => 600})
        end
      end

      context "when the target wallet is terminated" do
        before { wallet_t.update!(status: :terminated) }

        it "allocates the fee as an untargeted fee" do
          expect(result.wallet_transactions).to eq({wallet_p => 600})
        end
      end

      context "when the target wallet is limited to another fee type" do
        let(:target_types) { %w[subscription] }

        it "still pays its targeted fee" do
          expect(result.wallet_transactions).to eq({wallet_t => 600})
        end
      end

      context "when a fall-through wallet is limited to another fee type" do
        let(:amount_cents) { 1500 }
        let(:first_types) { %w[subscription] }

        it "does not pay" do
          expect(result.wallet_transactions).to eq({wallet_t => 1000, wallet_u => 500})
        end
      end

      context "when a fall-through wallet is limited to another billable metric" do
        let(:amount_cents) { 1500 }

        before { create(:wallet_target, wallet: wallet_p, organization:, billable_metric: create(:billable_metric, organization:)) }

        it "does not pay" do
          expect(result.wallet_transactions).to eq({wallet_t => 1000, wallet_u => 500})
        end
      end

      context "when the fee exceeds every wallet" do
        let(:amount_cents) { 3500 }

        it "leaves what no wallet can pay due" do
          expect(result.wallet_transactions).to eq({wallet_p => 1000, wallet_t => 1000, wallet_u => 1000})
        end
      end

      context "with billable metric amounts" do
        let(:amount_cents) { 1500 }

        it "keeps the targeted key on whichever wallet paid" do
          expect(result.billable_metric_amounts).to eq({
            wallet_p => {subscription.id => {"#{billable_metric_id}/wallet-t" => 500}},
            wallet_t => {subscription.id => {"#{billable_metric_id}/wallet-t" => 1000}}
          })
        end
      end

      context "when the invoice was issued for the expiration of a wallet" do
        let(:fee) do
          create(:charge_fee, invoice:, subscription:, charge:, amount_cents: fee_amount_cents, precise_amount_cents: fee_amount_cents,
            taxes_precise_amount_cents: 0)
        end
        let(:invoice) do
          create(:invoice, customer:, currency: "EUR", invoice_type: :progressive_billing, taxes_amount_cents:,
            total_amount_cents: amount_cents, progressive_billing_trigger: :wallet_expiration)
        end

        before { create(:applied_wallet_expiration, invoice:, wallet: wallet_u) }

        it "still spends the expiring wallet before the others for an untargeted fee" do
          expect(result.wallet_transactions).to eq({wallet_u => 600})
        end

        context "with a fee targeted at another wallet" do
          let(:fee) do
            create(:charge_fee, invoice:, subscription:, charge:, amount_cents: fee_amount_cents, precise_amount_cents: fee_amount_cents,
              taxes_precise_amount_cents: 0, grouped_by: {"target_wallet_code" => "wallet-t"})
          end
          let(:amount_cents) { 1500 }

          it "lets the target pay first, then the expiring wallet on what remains" do
            expect(result.wallet_transactions).to eq({wallet_t => 1000, wallet_u => 500})
          end
        end

        context "with fees targeted at the expiring wallet and at another wallet, and an untargeted fee" do
          let(:amount_cents) { 350 }
          let(:fee_amount_cents) { 200 }
          let(:fee) do
            create(:charge_fee, invoice:, subscription:, charge:, amount_cents: 200, precise_amount_cents: 200,
              taxes_precise_amount_cents: 0, grouped_by: {"target_wallet_code" => "wallet-t"})
          end

          before do
            wallet_u.update!(balance_cents: 100, credits_balance: 1.0)
            create(:charge_fee, invoice:, subscription:, charge:, amount_cents: 50, precise_amount_cents: 50,
              taxes_precise_amount_cents: 0, grouped_by: {"target_wallet_code" => "wallet-u"})
            create(:charge_fee, invoice:, subscription:, charge:, amount_cents: 100, precise_amount_cents: 100,
              taxes_precise_amount_cents: 0)
          end

          it "pays each targeted fee from its own target, then the untargeted fee from the expiring wallet, the priority wallet paying the last 50" do
            expect(result.wallet_transactions).to eq({wallet_t => 200, wallet_u => 100, wallet_p => 50})
          end
        end
      end

      context "when the flag is off" do
        let(:flags) { [] }
        let(:amount_cents) { 1500 }

        it "keeps the targeted fee on its wallet only" do
          expect(result.wallet_transactions).to eq({wallet_t => 1000})
        end
      end

      context "when events_targeting_wallets is off" do
        before { organization.update!(premium_integrations: []) }

        it "ignores the target code, flag or not" do
          expect(result.wallet_transactions).to eq({wallet_p => 600})
        end
      end
    end
  end
end
