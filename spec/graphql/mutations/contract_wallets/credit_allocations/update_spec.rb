# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWallets::CreditAllocations::Update do
  subject(:execution) do
    execute_graphql(
      current_user: membership.user,
      current_organization: organization,
      permissions: required_permission,
      query: mutation,
      variables: {input:}
    )
  end

  let_it_be(:organization, refind: true) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
  let_it_be(:membership) { create(:membership, organization:) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }

  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD") }
  let(:required_permission) { "contracts:update" }
  let(:credit_allocation) do
    create(
      :catalog_wallet_credit_allocation,
      organization:,
      catalog_wallet: contract_wallet,
      product:,
      code: "monthly_credits",
      credit_amount_cents: 10_000,
      priority: 10,
      billing_cycles: 3
    )
  end
  let(:credit_allocation_id) { credit_allocation.id }
  let(:input) { {id: credit_allocation_id, priority: 20, creditAmount: "250.5", billingCycles: 6} }
  let(:mutation) do
    <<~GQL
      mutation($input: UpdateContractWalletCreditAllocationInput!) {
        updateContractWalletCreditAllocation(input: $input) {
          id walletId code trigger productCode productFilterCode creditAmount thresholdCredits
          purchaseAmountCents invoiceRequiresSuccessfulPayment billingCycles grantedBillingCycles
          remainingBillingCycles priority currency
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "updates the priority, the amount and the billing cycles" do
    create(
      :catalog_wallet_transaction,
      :billing_cycle_grant,
      organization:,
      catalog_wallet: contract_wallet,
      credit_allocation:,
      source_cycle_started_at: Time.current.beginning_of_month
    )

    response = execution["data"]["updateContractWalletCreditAllocation"]

    expect(credit_allocation.reload).to have_attributes(priority: 20, credit_amount_cents: 25_050, billing_cycles: 6, code: "monthly_credits")
    expect(response).to eq(
      "id" => credit_allocation.id,
      "walletId" => contract_wallet.id,
      "code" => "monthly_credits",
      "trigger" => "billing_cycle",
      "productCode" => "api_calls",
      "productFilterCode" => nil,
      "creditAmount" => "250.50",
      "thresholdCredits" => nil,
      "purchaseAmountCents" => nil,
      "invoiceRequiresSuccessfulPayment" => nil,
      "billingCycles" => 6,
      "grantedBillingCycles" => 1,
      "remainingBillingCycles" => 5, # 6 cycles - 1 granted
      "priority" => 20,
      "currency" => "USD"
    )
  end

  context "with an ongoing_balance credit allocation" do
    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: contract_wallet, code: "top_up", priority: 10)
    end
    let(:input) do
      {id: credit_allocation_id, thresholdCredits: "50", purchaseAmountCents: "9000", invoiceRequiresSuccessfulPayment: false}
    end

    it "updates its threshold and purchase settings" do
      response = execution["data"]["updateContractWalletCreditAllocation"]

      expect(credit_allocation.reload).to have_attributes(
        threshold_amount_cents: 5_000,
        purchase_amount_cents: 9_000,
        invoice_requires_successful_payment: false
      )
      expect(response).to include(
        "thresholdCredits" => "50.00",
        "purchaseAmountCents" => "9000",
        "invoiceRequiresSuccessfulPayment" => false,
        "grantedBillingCycles" => nil,
        "remainingBillingCycles" => nil,
        "priority" => 10
      )
    end
  end

  context "with the same code" do
    let(:input) { {id: credit_allocation_id, code: "monthly_credits", priority: 5} }

    it "accepts it" do
      expect(execution["data"]["updateContractWalletCreditAllocation"]).to include("code" => "monthly_credits", "priority" => 5)
    end
  end

  context "with another code" do
    let(:input) { {id: credit_allocation_id, code: "renamed"} }

    it "returns value_cannot_be_changed on code and keeps the code" do
      expect_unprocessable_entity(execution, details: {code: ["value_cannot_be_changed"]})
      expect(credit_allocation.reload.code).to eq("monthly_credits")
    end
  end

  context "with a null credit amount" do
    let(:input) { {id: credit_allocation_id, creditAmount: nil} }

    it "returns value_is_mandatory on creditAmount and keeps the amount" do
      expect_unprocessable_entity(execution, details: {creditAmount: ["value_is_mandatory"]})
      expect(credit_allocation.reload.credit_amount_cents).to eq(10_000)
    end
  end

  context "when the contract has ended" do
    let(:contract) { create(:contract, :terminated, organization:, customer:) }

    it "returns contract_not_live and keeps the credit allocation" do
      expect_forbidden_code("contract_not_live")
      expect(credit_allocation.reload.priority).to eq(10)
    end
  end

  context "when the wallet has ended" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
    end

    it "returns wallet_terminated and keeps the credit allocation" do
      expect_forbidden_code("wallet_terminated")
      expect(credit_allocation.reload.priority).to eq(10)
    end
  end

  context "when the credit allocation does not exist" do
    let(:credit_allocation_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
    end
  end

  context "when the credit allocation belongs to another organization" do
    let(:credit_allocation_id) { create(:catalog_wallet_credit_allocation, priority: 10).id }

    it "returns a not found error and keeps it" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
      expect(CatalogWalletCreditAllocation.find(credit_allocation_id).priority).to eq(10)
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error and keeps the credit allocation" do
      expect_forbidden_code("feature_unavailable")
      expect(credit_allocation.reload.priority).to eq(10)
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
    end
  end
end
