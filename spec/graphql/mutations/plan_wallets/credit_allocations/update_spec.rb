# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::CreditAllocations::Update do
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
  let(:credit_allocation) do
    create(
      :plan_wallet_credit_allocation,
      organization:,
      plan_wallet:,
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
      mutation($input: UpdatePlanWalletCreditAllocationInput!) {
        updatePlanWalletCreditAllocation(input: $input) {
          id walletId code trigger productCode productFilterCode creditAmount thresholdCredits
          purchaseAmountCents invoiceRequiresSuccessfulPayment billingCycles priority currency
        }
      }
    GQL
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "updates the priority, the amount and the billing cycles" do
    response = execution["data"]["updatePlanWalletCreditAllocation"]

    expect(credit_allocation.reload).to have_attributes(priority: 20, credit_amount_cents: 25_050, billing_cycles: 6, code: "monthly_credits")
    expect(response).to eq(
      "id" => credit_allocation.id,
      "walletId" => plan_wallet.id,
      "code" => "monthly_credits",
      "trigger" => "billing_cycle",
      "productCode" => "api_calls",
      "productFilterCode" => nil,
      "creditAmount" => "250.50",
      "thresholdCredits" => nil,
      "purchaseAmountCents" => nil,
      "invoiceRequiresSuccessfulPayment" => nil,
      "billingCycles" => 6,
      "priority" => 20,
      "currency" => "USD"
    )
  end

  context "with an ongoing_balance credit allocation" do
    let(:credit_allocation) do
      create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "top_up", priority: 10)
    end
    let(:input) do
      {id: credit_allocation_id, thresholdCredits: "50", purchaseAmountCents: "9000", invoiceRequiresSuccessfulPayment: false}
    end

    it "updates its threshold and purchase settings" do
      response = execution["data"]["updatePlanWalletCreditAllocation"]

      expect(credit_allocation.reload).to have_attributes(
        threshold_amount_cents: 5_000,
        purchase_amount_cents: 9_000,
        invoice_requires_successful_payment: false
      )
      expect(response).to include(
        "thresholdCredits" => "50.00",
        "purchaseAmountCents" => "9000",
        "invoiceRequiresSuccessfulPayment" => false,
        "priority" => 10
      )
    end
  end

  context "with a new code while the plan has no contract" do
    let(:input) { {id: credit_allocation_id, code: "renamed"} }

    it "renames the credit allocation" do
      expect(execution["data"]["updatePlanWalletCreditAllocation"]["code"]).to eq("renamed")
      expect(credit_allocation.reload.code).to eq("renamed")
    end
  end

  context "with a new code once the plan has a contract" do
    let(:input) { {id: credit_allocation_id, code: "renamed"} }

    before { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:) }

    it "returns plan_locked on code and keeps the code" do
      expect_unprocessable_entity(execution, details: {code: ["plan_locked"]})
      expect(credit_allocation.reload.code).to eq("monthly_credits")
    end
  end

  context "with a null priority" do
    let(:input) { {id: credit_allocation_id, priority: nil} }

    it "returns value_is_mandatory on priority" do
      expect_unprocessable_entity(execution, details: {priority: ["value_is_mandatory"]})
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
    let(:credit_allocation_id) { create(:plan_wallet_credit_allocation, priority: 10).id }

    it "returns a not found error and keeps it" do
      expect_not_found(execution, details: {creditAllocation: ["not_found"]})
      expect(PlanWalletCreditAllocation.find(credit_allocation_id).priority).to eq(10)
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
