# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Target-first allocation parity", :premium do # rubocop:disable RSpec/DescribeClass
  let(:organization) do
    create(:organization, premium_integrations: ["events_targeting_wallets"], feature_flags: ["top_prio_wallet_stamping"])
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

  let(:ongoing_split) do
    Wallets::Balance::AllocateOngoingUsageByWalletsService.call!(
      customer:,
      wallets:,
      current_usage_fees: fees,
      draft_invoices_fees: [],
      progressive_billing_fees: [],
      pay_in_advance_fees: []
    ).wallet_allocations
  end

  before do
    wallets
    fees
  end

  it "gives the same per-wallet split through the invoice and the ongoing allocator" do
    expect(invoice_split).to eq({wallet_p => 500, wallet_t => 800, wallet_u => 600})
    expect(ongoing_split).to eq({wallet_p => 500, wallet_t => 800, wallet_u => 600})
  end
end
