# frozen_string_literal: true

require "rails_helper"

describe ContractWallets::CreateService do
  subject(:result) { described_class.call(contract:, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, currency: "USD") }
  let_it_be(:tax) { create(:tax, organization:, code: "vat_20") }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }

  let(:contract) { create(:contract, organization:, customer:) }
  let(:params) do
    {
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "Prepaid credits",
      currency: "USD",
      tax_application: "tax_on_purchase",
      tax_codes: ["vat_20"],
      scope: [{type: "contract", fee_types: ["metered"]}, {type: "contract", product_code: "api_calls"}],
      priority: 10,
      top_up_min_amount_cents: 1000,
      top_up_max_amount_cents: 50_000,
      metadata: {team: "growth"}
    }
  end

  before { allow(Utils::ActivityLog).to receive(:produce).and_call_original }

  it "creates an empty wallet on the contract with its taxes, scope and metadata" do
    expect { result }.to change(contract.wallets, :count).by(1)

    expect(result).to be_success
    expect(result.contract_wallet).to have_attributes(
      organization_id: organization.id,
      contract_id: contract.id,
      customer_id: customer.id,
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "Prepaid credits",
      currency: "USD",
      tax_application: "tax_on_purchase",
      priority: 10,
      top_up_min_amount_cents: 1000,
      top_up_max_amount_cents: 50_000,
      balance_cents: 0
    )
    expect(result.contract_wallet.taxes).to eq([tax])
    expect(result.contract_wallet.selectors.map { [it.selector_type, it.fee_type, it.product_id] })
      .to match_array([["fee_type", "metered", nil], ["product", nil, product.id]])
    expect(result.contract_wallet.metadata.value).to eq({"team" => "growth"})
  end

  it "logs the creation" do
    result

    expect(Utils::ActivityLog).to have_received(:produce).with(result.contract_wallet, "contract_wallet.created", after_commit: true)
  end

  it "locks the contract without holding back the rows that reference it" do
    statements = capture_sql { result }

    expect(statements).to include(a_string_matching(/FROM "contracts".*FOR NO KEY UPDATE/))
  end

  it "flags the contract for a wallet refresh without enqueueing it" do
    expect { result }.not_to have_enqueued_job(CatalogWallets::RefreshJob)

    expect(contract.reload.awaiting_wallet_refresh).to be(true)
  end

  context "with only the required fields" do
    let(:params) { {code: "ai_credits", currency: "USD"} }

    it "creates an untaxed wallet open to every fee, with the defaults" do
      expect(result).to be_success
      expect(result.contract_wallet).to have_attributes(
        name: nil, tax_application: "tax_on_consumption", priority: 50, top_up_min_amount_cents: nil, top_up_max_amount_cents: nil
      )
      expect(result.contract_wallet.taxes).to be_empty
      expect(result.contract_wallet.selectors).to be_empty
      expect(result.contract_wallet.metadata).to be_nil
    end
  end

  context "with credit allocations" do
    let(:rate_card) { create(:rate_card, organization:, product:) }
    let(:billing_cycle_params) do
      {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", credit_amount: "100", priority: 10}
    end
    let(:ongoing_balance_params) do
      {
        code: "top_up",
        trigger: "ongoing_balance",
        credit_amount: "50",
        threshold_credits: "0",
        purchase_amount_cents: 0,
        invoice_requires_successful_payment: false,
        priority: 1
      }
    end
    let(:credit_allocations) { [billing_cycle_params, ongoing_balance_params] }
    let(:params) { super().merge(credit_allocations:) }
    let(:written_rows) do
      -> {
        [
          CatalogWallet.count, CatalogWalletCreditAllocation.count, CatalogWalletAppliedTax.count,
          CatalogWalletSelector.count, Metadata::ItemMetadata.count
        ]
      }
    end

    let(:rate_starts_at) { Time.current.beginning_of_day }
    let(:card_dates) { {effective_date: Date.current} }

    before do
      create(:rate_card_rate, organization:, rate_card:, effective_from: rate_starts_at, billing_interval_unit: "month")
      create(:contract_rate_card, organization:, contract:, rate_card:, **card_dates)
    end

    it "creates the wallet with its credit allocations in request order" do
      expect(result).to be_success
      expect(result.contract_wallet.credit_allocations.order(:created_at, :id).map { it.slice(:code, :trigger, :product_id, :credit_amount_cents, :threshold_amount_cents, :priority) })
        .to eq([
          {"code" => "monthly_credits", "trigger" => "billing_cycle", "product_id" => product.id, "credit_amount_cents" => 10_000, "threshold_amount_cents" => nil, "priority" => 10},
          {"code" => "top_up", "trigger" => "ongoing_balance", "product_id" => nil, "credit_amount_cents" => 5_000, "threshold_amount_cents" => 0, "priority" => 1}
        ])
    end

    it "logs the wallet creation only" do
      result

      expect(Utils::ActivityLog).to have_received(:produce).once
      expect(Utils::ActivityLog).to have_received(:produce).with(result.contract_wallet, "contract_wallet.created", after_commit: true)
    end

    it "enqueues no job" do
      expect { result }.not_to have_enqueued_job
    end

    context "when catalog wallets are enabled" do
      let(:organization) { create(:organization, feature_flags: %w[catalog_wallets]) }
      let(:customer) { create(:customer, organization:, currency: "USD") }
      let(:product) { create(:product, organization:, code: "api_calls") }
      let(:contract) { create(:contract, organization:, customer:, started_at: Time.utc(2026, 1, 1)) }
      let(:rate_starts_at) { Time.utc(2026, 1, 1) }
      let(:card_dates) { {effective_date: Date.new(2026, 1, 1), billing_anchor_date: Date.new(2026, 1, 1)} }
      let(:params) { {code: "ai_credits", currency: "USD", credit_allocations:} }

      around { |example| travel_to(Time.utc(2026, 3, 15)) { example.run } }

      it "dates the first billing_cycle grant at the next cycle start" do
        expect(result).to be_success
        expect(result.contract_wallet.credit_allocations.to_h { [it.code, it.next_grant_at] })
          .to eq("monthly_credits" => Time.utc(2026, 4, 1), "top_up" => nil)
      end
    end

    context "when a credit allocation has too many decimals" do
      let(:ongoing_balance_params) { super().merge(credit_amount: "100.005") }

      it "fails on that credit allocation and writes nothing" do
        expect { result }.not_to change(&written_rows)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({"credit_allocations[1].credit_amount": ["value_is_invalid"]})
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end

      context "when the caller holds a transaction" do
        subject(:result) { ApplicationRecord.transaction { described_class.call(contract:, params:) } }

        it "writes nothing" do
          expect { result }.not_to change(&written_rows)

          expect(result).not_to be_success
        end
      end
    end

    context "when the contract does not price the product" do
      let(:billing_cycle_params) { super().merge(product_code: create(:product, organization:).code) }

      it "fails on the product of that credit allocation and writes nothing" do
        expect { result }.not_to change(&written_rows)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({"credit_allocations[0].product_code": ["product_not_priced"]})
      end
    end

    context "when a credit allocation has no priority" do
      let(:billing_cycle_params) { super().except(:priority) }

      it "fails on the priority of that credit allocation and writes nothing" do
        expect { result }.not_to change(&written_rows)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({"credit_allocations[0].priority": ["value_is_mandatory"]})
      end
    end

    context "with two ongoing_balance credit allocations" do
      let(:credit_allocations) { [ongoing_balance_params, ongoing_balance_params.merge(code: "second_top_up")] }

      it "fails on the trigger of the second credit allocation and writes nothing" do
        expect { result }.not_to change(&written_rows)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({"credit_allocations[1].trigger": ["value_already_exist"]})
        expect(Utils::ActivityLog).not_to have_received(:produce)
      end
    end

    context "with two credit allocations sharing a code" do
      let(:credit_allocations) { [billing_cycle_params, ongoing_balance_params.merge(code: "monthly_credits")] }

      it "fails on the code of the second credit allocation and writes nothing" do
        expect { result }.not_to change(&written_rows)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({"credit_allocations[1].code": ["value_already_exist"]})
      end
    end

    context "with a null list" do
      let(:credit_allocations) { nil }

      it "creates the wallet without credit allocations" do
        expect(result).to be_success
        expect(result.contract_wallet.credit_allocations).to be_empty
      end
    end

    context "with an empty list" do
      let(:credit_allocations) { [] }

      it "creates the wallet without credit allocations" do
        expect(result).to be_success
        expect(result.contract_wallet.credit_allocations).to be_empty
      end
    end
  end

  context "when the contract is pending" do
    let(:contract) { create(:contract, :pending, organization:, customer:) }

    it "creates the wallet" do
      expect(result).to be_success
    end
  end

  context "when the contract has a plan" do
    let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
    let(:contract) { create(:contract, organization:, customer:, catalog_plan:) }

    it "creates the wallet without changing the plan" do
      expect { result }.not_to change(catalog_plan.wallets, :count)

      expect(result).to be_success
    end
  end

  context "when the contract does not exist" do
    let(:contract) { nil }

    it "returns a contract not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("contract")
    end
  end

  [:terminated, :canceled].each do |status|
    context "when the contract is #{status}" do
      let(:contract) { create(:contract, status, organization:, customer:) }

      it "refuses it and writes nothing" do
        expect { result }.not_to change(CatalogWallet, :count)

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ForbiddenFailure)
        expect(result.error.code).to eq("contract_not_live")
      end
    end
  end

  context "when the contract has ended since it was loaded" do
    before do
      contract
      Contract.find(contract.id).update!(status: :terminated, terminated_at: Time.current)
    end

    it "refuses it and writes nothing" do
      expect { result }.not_to change(CatalogWallet, :count)

      expect(result).not_to be_success
      expect(result.error.code).to eq("contract_not_live")
    end
  end

  describe "refused params" do
    [
      ["a currency other than the contract's", {currency: "EUR"}, {currency: ["currency_does_not_match"]}],
      ["no currency", {currency: nil}, {currency: ["value_is_invalid"]}],
      ["no code", {code: nil}, {code: ["value_is_mandatory"]}],
      ["a code that is not URL safe", {code: "ai credits"}, {code: ["value_is_invalid"]}],
      ["metadata that is not an object", {metadata: "growth"}, {metadata: ["value_is_invalid"]}],
      ["a metadata value that is not a string", {metadata: {seats: 5}}, {metadata: ["value_is_invalid"]}],
      ["tax codes that are not a list", {tax_codes: "vat_20"}, {tax_codes: ["value_is_invalid"]}],
      ["an unknown tax application", {tax_application: "tax_free"}, {tax_application: ["value_is_invalid"]}, {tax_application: {allowed_values: %w[tax_on_consumption tax_on_purchase]}}],
      ["a priority above 50", {priority: 51}, {priority: ["value_is_out_of_range"]}, {priority: {max: 50}}],
      ["a priority that is not a number", {priority: "high"}, {priority: ["value_is_invalid"]}],
      ["a fractional top-up maximum", {top_up_max_amount_cents: 60_000.5}, {top_up_max_amount_cents: ["value_is_invalid"]}],
      ["a top-up minimum above the maximum", {top_up_min_amount_cents: 50_001}, {top_up_max_amount_cents: ["value_is_out_of_range"]}, {top_up_max_amount_cents: {min: 50_001}}],
      ["a scope that is not a list", {scope: {}}, {scope: ["value_is_invalid"]}],
      ["a selector that does not exist", {scope: [{type: "contract", product_code: "unknown"}]}, {"scope[0].product_code": ["product_not_found"]}],
      ["credit allocations that are a string", {credit_allocations: "monthly"}, {credit_allocations: ["value_is_invalid"]}],
      ["credit allocations that are an object", {credit_allocations: {code: "monthly"}}, {credit_allocations: ["value_is_invalid"]}],
      ["a credit allocation that is a string", {credit_allocations: ["monthly"]}, {"credit_allocations[0]": ["value_is_invalid"]}],
      ["a credit allocation with an unknown trigger", {credit_allocations: [{code: "weekly", trigger: "weekly", credit_amount: "10", priority: 1}]}, {"credit_allocations[0].trigger": ["value_is_invalid"]}, {"credit_allocations[0].trigger": {allowed_values: %w[billing_cycle ongoing_balance]}}],
      ["a credit allocation that is a number", {credit_allocations: [{code: "top_up", trigger: "ongoing_balance", credit_amount: "50", threshold_credits: "0", purchase_amount_cents: 0, invoice_requires_successful_payment: false, priority: 1}, 1]}, {"credit_allocations[1]": ["value_is_invalid"]}]
    ].each do |description, overrides, messages, meta|
      context "with #{description}" do
        let(:params) { super().merge(overrides) }

        it "fails on that field and writes nothing" do
          expect { result }.not_to change { [CatalogWallet.count, CatalogWalletAppliedTax.count, CatalogWalletSelector.count, Metadata::ItemMetadata.count, CatalogWalletCreditAllocation.count] }

          expect(result).not_to be_success
          expect(result.error.messages).to eq(messages)
          expect(result.error.meta).to eq(meta || {})
        end
      end
    end

    context "with a tax that does not exist" do
      let(:params) { super().merge(tax_codes: %w[vat_20 unknown]) }

      it "returns a tax not found failure and writes nothing" do
        expect { result }.not_to change { [CatalogWallet.count, CatalogWalletAppliedTax.count] }

        expect(result).not_to be_success
        expect(result.error.resource).to eq("tax")
      end
    end
  end

  context "when the contract already has a wallet with that code" do
    before { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits") }

    it "fails on the code" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({code: ["value_already_exist"]})
    end

    context "when that wallet is deleted" do
      before { contract.wallets.find_by(code: "ai_credits").discard! }

      it "creates the wallet" do
        expect(result).to be_success
      end
    end

    context "when a concurrent request wrote it after the uniqueness check" do
      let(:uniqueness_check) { CatalogWallet.validators_on(:code).grep(ActiveRecord::Validations::UniquenessValidator).sole }

      before { allow(uniqueness_check).to receive(:validate_each) }

      it "fails on the code and writes nothing" do
        expect { result }.not_to change(CatalogWallet, :count)

        expect(result).not_to be_success
        expect(result.error.messages).to eq({code: ["value_already_exist"]})
      end
    end
  end

  context "when another contract has a wallet with that code" do
    before { create(:catalog_wallet, organization:, code: "ai_credits") }

    it "creates the wallet" do
      expect(result).to be_success
    end
  end
end
