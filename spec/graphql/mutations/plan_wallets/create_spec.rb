# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::PlanWallets::Create do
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
  let_it_be(:tax) { create(:tax, organization:, code: "vat_20") }

  let(:required_permission) { "plans:update" }
  let(:plan_id) { catalog_plan.id }
  let(:scope) do
    [
      {type: "contract", feeTypes: ["metered"]},
      {type: "contract", productCode: "api_calls", withProductFilters: true},
      {type: "contract", productCode: "api_calls", productFilterCodes: ["premium_model"]}
    ]
  end
  let(:input) do
    {
      planId: plan_id,
      code: "ai_credits",
      name: "AI credits",
      invoiceDisplayName: "Prepaid credits",
      currency: "USD",
      taxApplication: "tax_on_purchase",
      priority: 10,
      topUpMinAmountCents: "1000",
      topUpMaxAmountCents: "50000",
      taxCodes: ["vat_20"],
      scope:,
      metadata: [{key: "team", value: "growth"}]
    }
  end
  let(:mutation) do
    <<~GQL
      mutation($input: CreatePlanWalletInput!) {
        createPlanWallet(input: $input) {
          id code name invoiceDisplayName currency taxApplication priority
          topUpMinAmountCents topUpMaxAmountCents
          scope { type feeTypes productCode withProductFilters productFilterCodes }
          taxes { id code }
          metadata { key value }
        }
      }
    GQL
  end

  before_all do
    product = create(:product, organization:, code: "api_calls")
    create(:product_filter, organization:, product:, code: "premium_model")
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "plans:update"

  it "adds the wallet template to the plan and returns it" do
    response = execution["data"]["createPlanWallet"]
    plan_wallet = catalog_plan.wallets.sole

    expect(response).to eq(
      "id" => plan_wallet.id,
      "code" => "ai_credits",
      "name" => "AI credits",
      "invoiceDisplayName" => "Prepaid credits",
      "currency" => "USD",
      "taxApplication" => "tax_on_purchase",
      "priority" => 10,
      "topUpMinAmountCents" => "1000",
      "topUpMaxAmountCents" => "50000",
      # One entry of each shape the services accept, in the order sent.
      "scope" => [
        {"type" => "contract", "feeTypes" => ["metered"], "productCode" => nil, "withProductFilters" => nil, "productFilterCodes" => nil},
        {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => true, "productFilterCodes" => nil},
        {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => nil, "productFilterCodes" => ["premium_model"]}
      ],
      "taxes" => [{"id" => tax.id, "code" => "vat_20"}],
      "metadata" => [{"key" => "team", "value" => "growth"}]
    )
    expect(plan_wallet).to have_attributes(organization_id: organization.id, taxes: [tax], top_up_min_amount_cents: 1000)
    expect(plan_wallet.metadata.value).to eq({"team" => "growth"})
  end

  context "with the required fields only" do
    let(:input) { {planId: plan_id, code: "ai_credits", currency: "USD"} }

    it "creates the wallet template with no scope, taxes or metadata" do
      response = execution["data"]["createPlanWallet"]

      expect(response).to eq(
        "id" => catalog_plan.wallets.sole.id,
        "code" => "ai_credits",
        "name" => nil,
        "invoiceDisplayName" => nil,
        "currency" => "USD",
        "taxApplication" => "tax_on_consumption",
        "priority" => 50,
        "topUpMinAmountCents" => nil,
        "topUpMaxAmountCents" => nil,
        "scope" => [],
        "taxes" => [],
        "metadata" => nil
      )
    end
  end

  context "with a null scope" do
    let(:scope) { nil }

    it "creates the wallet template with an empty scope" do
      expect(execution["data"]["createPlanWallet"]["scope"]).to eq([])
      expect(catalog_plan.wallets.sole.selectors).to be_empty
    end
  end

  context "with a code the plan already uses" do
    before { create(:plan_wallet, organization:, catalog_plan:, code: "ai_credits", currency: "USD") }

    it "returns value_already_exist on code and adds nothing" do
      expect { execution }.not_to change(PlanWallet, :count)

      expect_unprocessable_entity(execution, details: {code: ["value_already_exist"]})
    end
  end

  context "with a currency other than the plan's" do
    let(:input) { super().merge(currency: "EUR") }

    it "returns currency_does_not_match on currency and adds nothing" do
      expect { execution }.not_to change(PlanWallet, :count)

      expect_unprocessable_entity(execution, details: {currency: ["currency_does_not_match"]})
    end
  end

  context "with a scope entry that has both filter codes and the filters flag" do
    let(:scope) { [{type: "contract", productCode: "api_calls", withProductFilters: false, productFilterCodes: ["premium_model"]}] }

    it "returns value_is_invalid on the camelized entry field" do
      expect { execution }.not_to change(PlanWallet, :count)

      expect_unprocessable_entity(execution, details: {"scope[0].withProductFilters": ["value_is_invalid"]})
    end
  end

  context "when the plan does not exist" do
    let(:plan_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {plan: ["not_found"]})
    end
  end

  context "when the plan belongs to another organization" do
    let(:plan_id) { create(:catalog_plan, organization: create(:organization), currency: "USD").id }

    it "returns a not found error and adds nothing" do
      expect { execution }.not_to change(PlanWallet, :count)

      expect_not_found(execution, details: {plan: ["not_found"]})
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
