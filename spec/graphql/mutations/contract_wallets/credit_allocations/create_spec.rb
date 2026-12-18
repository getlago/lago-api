# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWallets::CreditAllocations::Create do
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
  let(:contract_wallet_id) { contract_wallet.id }
  let(:input) do
    {
      contractWalletId: contract_wallet_id,
      code: "monthly_credits",
      trigger: "billing_cycle",
      productCode: "api_calls",
      creditAmount: "100",
      priority: 10,
      billingCycles: 3
    }
  end
  let(:ongoing_balance_input) do
    {
      contractWalletId: contract_wallet_id,
      code: "top_up",
      trigger: "ongoing_balance",
      creditAmount: "100",
      thresholdCredits: "20.5",
      purchaseAmountCents: "8000",
      invoiceRequiresSuccessfulPayment: true,
      priority: 5
    }
  end
  let(:mutation) do
    <<~GQL
      mutation($input: CreateContractWalletCreditAllocationInput!) {
        createContractWalletCreditAllocation(input: $input) {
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

  before do
    rate_card = create(:rate_card, organization:, product:)
    create(:rate_card_rate, organization:, rate_card:)
    create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.current)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "creates the billing_cycle credit allocation and returns it" do
    response = execution["data"]["createContractWalletCreditAllocation"]
    created = contract_wallet.credit_allocations.sole

    expect(created).to have_attributes(organization_id: organization.id, product:, credit_amount_cents: 10_000, billing_cycles: 3)
    expect(response).to eq(
      "id" => created.id,
      "walletId" => contract_wallet.id,
      "code" => "monthly_credits",
      "trigger" => "billing_cycle",
      "productCode" => "api_calls",
      "productFilterCode" => nil,
      "creditAmount" => "100.00",
      "thresholdCredits" => nil,
      "purchaseAmountCents" => nil,
      "invoiceRequiresSuccessfulPayment" => nil,
      "billingCycles" => 3,
      "grantedBillingCycles" => 0,
      "remainingBillingCycles" => 3, # 3 cycles - 0 granted
      "priority" => 10,
      "currency" => "USD"
    )
  end

  context "with an ongoing_balance credit allocation" do
    let(:input) { ongoing_balance_input }

    it "creates it and returns it" do
      response = execution["data"]["createContractWalletCreditAllocation"]
      created = contract_wallet.credit_allocations.sole

      expect(created).to have_attributes(credit_amount_cents: 10_000, threshold_amount_cents: 2_050, purchase_amount_cents: 8_000)
      expect(response).to eq(
        "id" => created.id,
        "walletId" => contract_wallet.id,
        "code" => "top_up",
        "trigger" => "ongoing_balance",
        "productCode" => nil,
        "productFilterCode" => nil,
        "creditAmount" => "100.00",
        "thresholdCredits" => "20.50",
        "purchaseAmountCents" => "8000",
        "invoiceRequiresSuccessfulPayment" => true,
        "billingCycles" => nil,
        "grantedBillingCycles" => nil,
        "remainingBillingCycles" => nil,
        "priority" => 5,
        "currency" => "USD"
      )
    end
  end

  context "with the code of a kept credit allocation" do
    before { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "monthly_credits") }

    it "returns value_already_exist on code and creates nothing" do
      expect { execution }.not_to change(CatalogWalletCreditAllocation, :count)

      expect_unprocessable_entity(execution, details: {code: ["value_already_exist"]})
    end
  end

  context "with a product not priced on the contract" do
    let(:input) { super().merge(productCode: create(:product, organization:, code: "storage").code) }

    it "returns product_not_priced on productCode and creates nothing" do
      expect_unprocessable_entity(execution, details: {productCode: ["product_not_priced"]})
      expect(CatalogWalletCreditAllocation.where(catalog_wallet_id: contract_wallet.id)).to be_empty
    end
  end

  context "when the contract has ended" do
    let(:contract) { create(:contract, :terminated, organization:, customer:) }

    it "returns contract_not_live and creates nothing" do
      expect_forbidden_code("contract_not_live")
      expect(CatalogWalletCreditAllocation.where(catalog_wallet_id: contract_wallet.id)).to be_empty
    end
  end

  context "when the wallet has ended" do
    let(:contract_wallet) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
    end

    it "returns wallet_terminated and creates nothing" do
      expect_forbidden_code("wallet_terminated")
      expect(CatalogWalletCreditAllocation.where(catalog_wallet_id: contract_wallet.id)).to be_empty
    end
  end

  context "when the wallet does not exist" do
    let(:contract_wallet_id) { SecureRandom.uuid }

    it "returns a not found error on the contract wallet" do
      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet is deleted" do
    let(:contract_wallet_id) do
      create(:catalog_wallet, organization:, customer:, contract:, code: "removed", deleted_at: Time.current).id
    end

    it "returns a not found error on the contract wallet and creates nothing" do
      expect { execution }.not_to change(CatalogWalletCreditAllocation, :count)

      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:other_organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:contract_wallet_id) { create(:catalog_wallet, organization: other_organization).id }

    it "returns a not found error on the contract wallet and creates nothing" do
      expect { execution }.not_to change(CatalogWalletCreditAllocation, :count)

      expect_not_found(execution, details: {contractWallet: ["not_found"]})
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error and creates nothing" do
      expect_forbidden_code("feature_unavailable")
      expect(CatalogWalletCreditAllocation.where(catalog_wallet_id: contract_wallet.id)).to be_empty
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
    end
  end
end
