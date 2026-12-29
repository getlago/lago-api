# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::CreditAllocations::Create do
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
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }
  let_it_be(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "prepaid", currency: "USD") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }

  let(:required_permission) { "plans:update" }
  let(:plan_wallet_id) { plan_wallet.id }
  let(:input) do
    {
      planWalletId: plan_wallet_id,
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
      planWalletId: plan_wallet_id,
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
      mutation($input: CreatePlanWalletCreditAllocationInput!) {
        createPlanWalletCreditAllocation(input: $input) {
          id walletId code trigger productCode productFilterCode creditAmount thresholdCredits
          purchaseAmountCents invoiceRequiresSuccessfulPayment billingCycles priority currency
        }
      }
    GQL
  end

  before_all do
    rate_card = create(:rate_card, organization:, product:)
    create(:rate_card_rate, organization:, rate_card:)
    create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "creates the billing_cycle credit allocation and returns it" do
    response = execution["data"]["createPlanWalletCreditAllocation"]
    created = plan_wallet.credit_allocations.sole

    expect(created).to have_attributes(organization_id: organization.id, product:, credit_amount_cents: 10_000, billing_cycles: 3)
    expect(response).to eq(
      "id" => created.id,
      "walletId" => plan_wallet.id,
      "code" => "monthly_credits",
      "trigger" => "billing_cycle",
      "productCode" => "api_calls",
      "productFilterCode" => nil,
      "creditAmount" => "100.00",
      "thresholdCredits" => nil,
      "purchaseAmountCents" => nil,
      "invoiceRequiresSuccessfulPayment" => nil,
      "billingCycles" => 3,
      "priority" => 10,
      "currency" => "USD"
    )
  end

  context "with an ongoing_balance credit allocation" do
    let(:input) { ongoing_balance_input }

    it "creates it and returns it" do
      response = execution["data"]["createPlanWalletCreditAllocation"]
      created = plan_wallet.credit_allocations.sole

      expect(created).to have_attributes(credit_amount_cents: 10_000, threshold_amount_cents: 2_050, purchase_amount_cents: 8_000)
      expect(response).to eq(
        "id" => created.id,
        "walletId" => plan_wallet.id,
        "code" => "top_up",
        "trigger" => "ongoing_balance",
        "productCode" => nil,
        "productFilterCode" => nil,
        "creditAmount" => "100.00",
        "thresholdCredits" => "20.50",
        "purchaseAmountCents" => "8000",
        "invoiceRequiresSuccessfulPayment" => true,
        "billingCycles" => nil,
        "priority" => 5,
        "currency" => "USD"
      )
    end
  end

  context "with the code of a kept credit allocation" do
    before { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_credits") }

    it "returns value_already_exist on code and creates nothing" do
      expect { execution }.not_to change(PlanWalletCreditAllocation, :count)

      expect_unprocessable_entity(execution, details: {code: ["value_already_exist"]})
    end
  end

  context "when the wallet already has an ongoing_balance credit allocation" do
    let(:input) { ongoing_balance_input }

    before { create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "first_top_up") }

    it "returns value_already_exist on trigger and creates nothing" do
      expect { execution }.not_to change(PlanWalletCreditAllocation, :count)

      expect_unprocessable_entity(execution, details: {trigger: ["value_already_exist"]})
    end
  end

  context "with a product code on an ongoing_balance credit allocation" do
    let(:input) { ongoing_balance_input.merge(productCode: "api_calls") }

    it "returns not_supported on productCode and creates nothing" do
      expect_unprocessable_entity(execution, details: {productCode: ["not_supported"]})
      expect(PlanWalletCreditAllocation.where(plan_wallet_id: plan_wallet.id)).to be_empty
    end
  end

  context "with a product not priced on the plan" do
    let(:input) { super().merge(productCode: create(:product, organization:, code: "storage").code) }

    it "returns product_not_priced on productCode and creates nothing" do
      expect_unprocessable_entity(execution, details: {productCode: ["product_not_priced"]})
      expect(PlanWalletCreditAllocation.where(plan_wallet_id: plan_wallet.id)).to be_empty
    end
  end

  context "when the wallet does not exist" do
    let(:plan_wallet_id) { SecureRandom.uuid }

    it "returns a not found error on the plan wallet" do
      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the wallet is deleted" do
    let(:plan_wallet_id) { create(:plan_wallet, organization:, catalog_plan:, code: "removed", deleted_at: Time.current).id }

    it "returns a not found error on the plan wallet and creates nothing" do
      expect { execution }.not_to change(PlanWalletCreditAllocation, :count)

      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the wallet belongs to another organization" do
    let(:other_organization) { create(:organization, feature_flags: %w[product_catalog catalog_wallets]) }
    let(:plan_wallet_id) { create(:plan_wallet, organization: other_organization).id }

    it "returns a not found error on the plan wallet and creates nothing" do
      expect { execution }.not_to change(PlanWalletCreditAllocation, :count)

      expect_not_found(execution, details: {planWallet: ["not_found"]})
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_graphql_error(result: execution, message: "feature_unavailable")
    end
  end
end
