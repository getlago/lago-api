# frozen_string_literal: true

require "rails_helper"

RSpec.describe Mutations::ContractWallets::Create do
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
  let_it_be(:tax) { create(:tax, organization:, code: "vat_20") }

  let(:required_permission) { "contracts:update" }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:contract_id) { contract.id }
  let(:scope) do
    [
      {type: "contract", feeTypes: ["metered"]},
      {type: "contract", productCode: "api_calls", withProductFilters: true},
      {type: "contract", productCode: "api_calls", productFilterCodes: ["premium_model"]}
    ]
  end
  let(:input) do
    {
      contractId: contract_id,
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
      mutation($input: CreateContractWalletInput!) {
        createContractWallet(input: $input) {
          id code name invoiceDisplayName currency taxApplication priority
          topUpMinAmountCents topUpMaxAmountCents balanceCents ongoingBalanceCents
          scope { type feeTypes productCode withProductFilters productFilterCodes }
          taxes { id code }
          metadata { key value }
          contract { id status currency }
        }
      }
    GQL
  end

  def expect_forbidden_code(code)
    expect(execution["errors"].first["extensions"]).to eq("status" => 403, "code" => code)
  end

  before_all do
    product = create(:product, organization:, code: "api_calls")
    create(:product_filter, organization:, product:, code: "premium_model")
  end

  it_behaves_like "requires current user"
  it_behaves_like "requires current organization"
  it_behaves_like "requires permission", "contracts:update"

  it "adds the wallet to the contract and returns it" do
    response = execution["data"]["createContractWallet"]
    contract_wallet = contract.wallets.sole

    expect(response).to eq(
      "id" => contract_wallet.id,
      "code" => "ai_credits",
      "name" => "AI credits",
      "invoiceDisplayName" => "Prepaid credits",
      "currency" => "USD",
      "taxApplication" => "tax_on_purchase",
      "priority" => 10,
      "topUpMinAmountCents" => "1000",
      "topUpMaxAmountCents" => "50000",
      "balanceCents" => "0",
      "ongoingBalanceCents" => "0",
      # One entry of each shape the services accept, in the order sent.
      "scope" => [
        {"type" => "contract", "feeTypes" => ["metered"], "productCode" => nil, "withProductFilters" => nil, "productFilterCodes" => nil},
        {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => true, "productFilterCodes" => nil},
        {"type" => "contract", "feeTypes" => nil, "productCode" => "api_calls", "withProductFilters" => nil, "productFilterCodes" => ["premium_model"]}
      ],
      "taxes" => [{"id" => tax.id, "code" => "vat_20"}],
      "metadata" => [{"key" => "team", "value" => "growth"}],
      "contract" => {"id" => contract.id, "status" => "active", "currency" => "USD"}
    )
    expect(contract_wallet).to have_attributes(organization_id: organization.id, customer_id: customer.id, taxes: [tax])
    expect(contract_wallet.metadata.value).to eq({"team" => "growth"})
  end

  %i[draft pending active].each do |status|
    context "with the required fields only on a #{status} contract" do
      let(:contract) { create(:contract, status, organization:, customer:) }
      let(:input) { {contractId: contract_id, code: "ai_credits", currency: "USD"} }

      it "creates the wallet with no scope, taxes or metadata" do
        expect(execution["data"]["createContractWallet"]).to eq(
          "id" => contract.wallets.sole.id,
          "code" => "ai_credits",
          "name" => nil,
          "invoiceDisplayName" => nil,
          "currency" => "USD",
          "taxApplication" => "tax_on_consumption",
          "priority" => 50,
          "topUpMinAmountCents" => nil,
          "topUpMaxAmountCents" => nil,
          "balanceCents" => "0",
          "ongoingBalanceCents" => "0",
          "scope" => [],
          "taxes" => [],
          "metadata" => nil,
          "contract" => {"id" => contract.id, "status" => status.to_s, "currency" => "USD"}
        )
      end
    end
  end

  context "with a null scope" do
    let(:scope) { nil }

    it "creates the wallet with an empty scope" do
      expect(execution["data"]["createContractWallet"]["scope"]).to eq([])
      expect(contract.wallets.sole.selectors).to be_empty
    end
  end

  %i[terminated canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "returns contract_not_live and adds nothing" do
        expect { execution }.not_to change(CatalogWallet, :count)

        expect_forbidden_code("contract_not_live")
      end
    end
  end

  context "with a code the contract already uses" do
    before { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits") }

    it "returns value_already_exist on code and adds nothing" do
      expect { execution }.not_to change(CatalogWallet, :count)

      expect_unprocessable_entity(execution, details: {code: ["value_already_exist"]})
    end
  end

  context "with a currency other than the contract's" do
    let(:input) { super().merge(currency: "EUR") }

    it "returns currency_does_not_match on currency and adds nothing" do
      contract

      expect { execution }.not_to change(CatalogWallet, :count)

      expect_unprocessable_entity(execution, details: {currency: ["currency_does_not_match"]})
    end
  end

  context "when the contract does not exist" do
    let(:contract_id) { SecureRandom.uuid }

    it "returns a not found error" do
      expect_not_found(execution, details: {contract: ["not_found"]})
    end
  end

  context "when the contract belongs to another organization" do
    let(:contract) { create(:contract, customer: create(:customer, currency: "USD")) }

    it "returns a not found error and adds nothing" do
      contract

      expect { execution }.not_to change(CatalogWallet, :count)

      expect_not_found(execution, details: {contract: ["not_found"]})
    end
  end

  context "when the organization is not on catalog wallets" do
    before { organization.update!(feature_flags: %w[product_catalog]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
      expect(contract.wallets).to be_empty
    end
  end

  context "when the organization is not on the product catalog" do
    before { organization.update!(feature_flags: %w[catalog_wallets]) }

    it "returns a feature unavailable error" do
      expect_forbidden_code("feature_unavailable")
      expect(contract.wallets).to be_empty
    end
  end
end
