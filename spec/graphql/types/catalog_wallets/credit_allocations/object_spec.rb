# frozen_string_literal: true

require "rails_helper"

RSpec.describe Types::CatalogWallets::CreditAllocations::Object do
  # The type the API exposes, under the owner-free name shared with contract wallets.
  subject(:exposed_type) { LagoApiSchema.get_type("WalletCreditAllocation") }

  it "has the expected fields with correct types" do
    expect(exposed_type).to eq(described_class)
    expect(exposed_type.fields.keys).to match_array(
      %w[
        id walletId code trigger productCode productFilterCode creditAmount thresholdCredits purchaseAmountCents
        invoiceRequiresSuccessfulPayment billingCycles grantedBillingCycles remainingBillingCycles priority currency
        createdAt updatedAt
      ]
    )
    expect(exposed_type).to have_field(:id).of_type("ID!")
    expect(exposed_type).to have_field(:wallet_id).of_type("ID!")
    expect(exposed_type).to have_field(:code).of_type("String!")
    expect(exposed_type).to have_field(:trigger).of_type("WalletCreditAllocationTriggerEnum!")
    expect(exposed_type).to have_field(:product_code).of_type("String")
    expect(exposed_type).to have_field(:product_filter_code).of_type("String")
    expect(exposed_type).to have_field(:credit_amount).of_type("String!")
    expect(exposed_type).to have_field(:threshold_credits).of_type("String")
    expect(exposed_type).to have_field(:purchase_amount_cents).of_type("BigInt")
    expect(exposed_type).to have_field(:invoice_requires_successful_payment).of_type("Boolean")
    expect(exposed_type).to have_field(:billing_cycles).of_type("Int")
    expect(exposed_type).to have_field(:granted_billing_cycles).of_type("Int")
    expect(exposed_type).to have_field(:remaining_billing_cycles).of_type("Int")
    expect(exposed_type).to have_field(:priority).of_type("Int!")
    expect(exposed_type).to have_field(:currency).of_type("CurrencyEnum!")
    expect(exposed_type).to have_field(:created_at).of_type("ISO8601DateTime!")
    expect(exposed_type).to have_field(:updated_at).of_type("ISO8601DateTime!")
  end

  describe "on a contract wallet allocation" do
    let(:customer) { create(:customer, currency: "USD") }
    let(:catalog_wallet) { create(:catalog_wallet, organization: customer.organization, customer:) }
    let(:billing_cycles) { 3 }
    let(:allocation) do
      create(:catalog_wallet_credit_allocation, organization: customer.organization, catalog_wallet:, billing_cycles:)
    end

    before do
      [[:billing_cycle_grant], [:billing_cycle_grant, :pending], [:billing_cycle_grant, :failed]].each_with_index do |traits, index|
        create(:catalog_wallet_transaction, *traits, organization: customer.organization, catalog_wallet:,
          credit_allocation: allocation, source_cycle_started_at: index.months.ago.beginning_of_month)
      end
    end

    it "resolves the contract wallet, its currency and the grant counts" do
      expect(run_graphql_field("WalletCreditAllocation.walletId", allocation)).to eq(catalog_wallet.id)
      expect(run_graphql_field("WalletCreditAllocation.currency", allocation)).to eq("USD")
      expect(run_graphql_field("WalletCreditAllocation.creditAmount", allocation)).to eq("100.00") # 10 000 cents in USD
      expect(run_graphql_field("WalletCreditAllocation.grantedBillingCycles", allocation)).to eq(2) # settled + pending, failed not counted
      expect(run_graphql_field("WalletCreditAllocation.remainingBillingCycles", allocation)).to eq(1) # 3 - 2
    end

    context "when the allocation is loaded through the list relation" do
      let(:listed_allocation) { CatalogWalletCreditAllocation.with_granted_billing_cycles.find(allocation.id) }

      before { allow(listed_allocation).to receive(:transactions).and_call_original }

      it "reads the count selected with it, without counting again" do
        expect(run_graphql_field("WalletCreditAllocation.grantedBillingCycles", listed_allocation)).to eq(2) # settled + pending
        expect(listed_allocation).not_to have_received(:transactions)
      end
    end

    context "when more cycles were granted than allowed" do
      let(:billing_cycles) { 1 }

      it "has no remaining cycle" do
        expect(run_graphql_field("WalletCreditAllocation.remainingBillingCycles", allocation)).to eq(0) # max(1 - 2, 0)
      end
    end

    context "when the billing cycles are unlimited" do
      let(:billing_cycles) { nil }

      it "has no remaining count" do
        expect(run_graphql_field("WalletCreditAllocation.grantedBillingCycles", allocation)).to eq(2)
        expect(run_graphql_field("WalletCreditAllocation.remainingBillingCycles", allocation)).to be_nil
      end
    end
  end

  describe "on an ongoing_balance contract wallet allocation" do
    let(:allocation) { create(:catalog_wallet_credit_allocation, :ongoing_balance) }

    it "has no grant counts" do
      expect(run_graphql_field("WalletCreditAllocation.walletId", allocation)).to eq(allocation.catalog_wallet_id)
      expect(run_graphql_field("WalletCreditAllocation.grantedBillingCycles", allocation)).to be_nil
      expect(run_graphql_field("WalletCreditAllocation.remainingBillingCycles", allocation)).to be_nil
    end
  end

  describe "on a plan wallet allocation" do
    let(:allocation) { create(:plan_wallet_credit_allocation, billing_cycles: 3) }

    it "resolves the plan wallet and has no grant counts" do
      expect(run_graphql_field("WalletCreditAllocation.walletId", allocation)).to eq(allocation.plan_wallet_id)
      expect(run_graphql_field("WalletCreditAllocation.currency", allocation)).to eq(allocation.plan_wallet.currency)
      expect(run_graphql_field("WalletCreditAllocation.grantedBillingCycles", allocation)).to be_nil
      expect(run_graphql_field("WalletCreditAllocation.remainingBillingCycles", allocation)).to be_nil
    end
  end
end
