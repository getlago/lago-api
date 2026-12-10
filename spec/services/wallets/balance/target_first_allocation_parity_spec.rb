# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Target-first allocation parity", :premium do # rubocop:disable RSpec/DescribeClass
  let(:organization) do
    create(:organization, premium_integrations: ["events_targeting_wallets"], feature_flags: ["top_prio_wallet_stamping"], clickhouse_events_store: true)
  end
  let(:customer) { create(:customer, organization:) }
  let(:subscription) { create(:subscription, customer:, organization:) }
  let(:targeting_charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
  let(:plain_charge) { create(:standard_charge, organization:, accepts_target_wallet: true) }
  let(:invoice) { create(:invoice, customer:, organization:, currency: "EUR", total_amount_cents: 1900) }

  let(:wallet_p) { create(:wallet, :with_inbound_transaction, customer:, organization:, code: "wallet-p", balance_cents: 500, credits_balance: 5.0, priority: 1) }
  let(:wallet_t) { create(:wallet, :with_inbound_transaction, customer:, organization:, code: "wallet-t", balance_cents: 800, credits_balance: 8.0, priority: 2) }
  let(:wallet_u) { create(:wallet, :with_inbound_transaction, customer:, organization:, code: "wallet-u", balance_cents: 2000, credits_balance: 20.0, priority: 3) }
  let(:wallets) { [wallet_p, wallet_t, wallet_u] }

  let(:fees) do
    [
      create(:charge_fee, invoice:, subscription:, charge: targeting_charge, organization:, amount_cents: 1200, precise_amount_cents: 1200,
        taxes_precise_amount_cents: 0, taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => "wallet-t"}),
      create(:charge_fee, invoice:, subscription:, charge: plain_charge, organization:, amount_cents: 700, precise_amount_cents: 700,
        taxes_precise_amount_cents: 0, taxes_amount_cents: 0, amount_currency: "EUR")
    ]
  end

  let(:invoice_split) do
    Credits::AllocatePrepaidCreditsByWalletsService.call!(invoice:).wallet_transactions
  end

  let(:ongoing_result) do
    Wallets::Balance::AllocateOngoingUsageByWalletsService.call!(
      customer:,
      wallets:,
      current_usage_fees: fees,
      draft_invoices_fees: [],
      progressive_billing_fees: [],
      pay_in_advance_fees: [],
      with_billable_metric_amounts: true
    )
  end
  let(:ongoing_split) { ongoing_result.wallet_allocations }

  before do
    wallets
    fees
  end

  it "gives the same per-wallet split through the invoice and the ongoing allocator" do
    expect(invoice_split).to eq({wallet_p => 500, wallet_t => 800, wallet_u => 600})
    expect(ongoing_split).to eq({wallet_p => 500, wallet_t => 800, wallet_u => 600})
  end

  context "with two fees targeted at two different wallets" do
    let(:fees) do
      [
        create(:charge_fee, invoice:, subscription:, charge: targeting_charge, organization:, amount_cents: 1200, precise_amount_cents: 1200,
          taxes_precise_amount_cents: 0, taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => "wallet-t"}),
        create(:charge_fee, invoice:, subscription:, charge: plain_charge, organization:, amount_cents: 300, precise_amount_cents: 300,
          taxes_precise_amount_cents: 0, taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => "wallet-u"})
      ]
    end
    let(:invoice) { create(:invoice, customer:, organization:, currency: "EUR", total_amount_cents: 1500) }

    it "gives the same per-wallet split through the invoice and the ongoing allocator" do
      expect(invoice_split).to eq({wallet_p => 400, wallet_t => 800, wallet_u => 300})
      expect(ongoing_split).to eq({wallet_p => 400, wallet_t => 800, wallet_u => 300})
    end
  end

  context "with a targeted fee next to a larger untargeted fee of a metric a wallet is limited to" do
    let(:wallet_p) { create(:wallet, :with_inbound_transaction, customer:, organization:, code: "wallet-p", balance_cents: 1000, credits_balance: 10.0, priority: 1) }
    let(:wallet_t) { create(:wallet, :with_inbound_transaction, customer:, organization:, code: "wallet-t", balance_cents: 10_000, credits_balance: 100.0, priority: 2) }
    let(:wallets) { [wallet_p, wallet_t] }
    let(:invoice) { create(:invoice, customer:, organization:, currency: "EUR", total_amount_cents: 3000) }
    let(:fees) do
      [
        create(:charge_fee, invoice:, subscription:, charge: plain_charge, organization:, amount_cents: 2000, precise_amount_cents: 2000,
          taxes_precise_amount_cents: 0, taxes_amount_cents: 0, amount_currency: "EUR"),
        create(:charge_fee, invoice:, subscription:, charge: targeting_charge, organization:, amount_cents: 1000, precise_amount_cents: 1000,
          taxes_precise_amount_cents: 0, taxes_amount_cents: 0, amount_currency: "EUR", grouped_by: {"target_wallet_code" => "wallet-p"})
      ]
    end
    let(:targeted_key) { "#{targeting_charge.billable_metric_id}/wallet-p" }

    before { create(:wallet_target, wallet: wallet_t, organization:, billable_metric: plain_charge.billable_metric) }

    it "gives the same per-wallet split through the invoice and the ongoing allocator" do
      expect(invoice_split).to eq({wallet_p => 1000, wallet_t => 2000})
      expect(ongoing_split).to eq({wallet_p => 1000, wallet_t => 2000})
    end

    it "records the targeted usage on the wallet that paid it in both" do
      invoice_amounts = Credits::AllocatePrepaidCreditsByWalletsService.call!(invoice:).billable_metric_amounts

      expect(invoice_amounts.dig(wallet_p, subscription.id, targeted_key)).to eq(1000)
      expect(invoice_amounts.dig(wallet_t, subscription.id) || {}).not_to have_key(targeted_key)
      expect(ongoing_result.billable_metric_amounts[wallet_p][subscription.id].values.first[targeted_key]).to eq(1000)
      expect(ongoing_result.billable_metric_amounts[wallet_t][subscription.id].values.first || {}).not_to have_key(targeted_key)
    end
  end
end
