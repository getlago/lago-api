# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletCreditAllocations::ValidateParamsService do
  subject(:result) { described_class.call(wallet: catalog_wallet, params:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }
  let_it_be(:product_filter) { create(:product_filter, organization:, product:, code: "premium_model") }

  let(:currency) { "USD" }
  let(:customer) { create(:customer, organization:, currency:) }
  let(:contract) { create(:contract, organization:, customer:) }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:) }
  let(:rate_card) { create(:rate_card, organization:, product:) }
  let(:rate_attributes) { {} }
  let(:effective_date) { Date.current }

  let(:billing_cycle_params) do
    {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", credit_amount: "100", priority: 10, billing_cycles: nil}
  end
  let(:ongoing_balance_params) do
    {
      code: "top_up",
      trigger: "ongoing_balance",
      credit_amount: "100",
      threshold_credits: "0",
      purchase_amount_cents: 0,
      invoice_requires_successful_payment: false,
      priority: 1
    }
  end
  let(:params) { billing_cycle_params }

  before do
    create(:rate_card_rate, organization:, rate_card:, **rate_attributes)
    create(:contract_rate_card, organization:, contract:, rate_card:, effective_date:)
  end

  shared_examples "a refused request" do |errors|
    it "fails with #{errors}" do
      expect(result).not_to be_success
      expect(result.error).to be_a(BaseService::ValidationFailure)
      expect(result.error.messages).to eq(errors)
      expect(result.attributes).to be_nil
    end
  end

  it "returns the columns of a billing_cycle product credit allocation" do
    expect(result).to be_success
    expect(result.attributes).to eq(
      code: "monthly_credits",
      trigger: "billing_cycle",
      product_id: product.id,
      product_filter_id: nil,
      credit_amount_cents: 10_000,
      billing_cycles: nil,
      priority: 10
    )
  end

  context "with string keys" do
    let(:params) { billing_cycle_params.deep_stringify_keys }

    it "reads them" do
      expect(result).to be_success
      expect(result.attributes).to include(code: "monthly_credits", credit_amount_cents: 10_000)
    end
  end

  context "with a number of billing cycles" do
    let(:params) { billing_cycle_params.merge(billing_cycles: 12) }

    it "returns it" do
      expect(result.attributes).to include(billing_cycles: 12)
    end
  end

  context "without billing_cycles" do
    let(:params) { billing_cycle_params.except(:billing_cycles) }

    it "returns them as unlimited" do
      expect(result).to be_success
      expect(result.attributes).to include(billing_cycles: nil)
    end
  end

  context "with a product filter credit allocation" do
    let(:params) { billing_cycle_params.merge(product_filter_code: "premium_model") }
    let(:rate_card) { create(:rate_card, organization:, product:, product_filter:) }

    it "returns the filter as its only source" do
      expect(result).to be_success
      expect(result.attributes).to eq(
        code: "monthly_credits",
        trigger: "billing_cycle",
        product_id: nil,
        product_filter_id: product_filter.id,
        credit_amount_cents: 10_000,
        billing_cycles: nil,
        priority: 10
      )
    end
  end

  context "with an ongoing_balance credit allocation" do
    let(:params) { ongoing_balance_params }

    it "returns the columns of the trigger" do
      expect(result).to be_success
      expect(result.attributes).to eq(
        code: "top_up",
        trigger: "ongoing_balance",
        credit_amount_cents: 10_000,
        threshold_amount_cents: 0,
        purchase_amount_cents: 0,
        invoice_requires_successful_payment: false,
        priority: 1
      )
    end

    context "with the billing_cycle fields sent as null" do
      let(:params) { ongoing_balance_params.merge(product_code: nil, product_filter_code: nil, billing_cycles: nil) }

      it "ignores them" do
        expect(result).to be_success
        expect(result.attributes).not_to include(:product_id, :product_filter_id, :billing_cycles)
      end
    end

    context "with a source that is not priced on the contract" do
      let(:rate_card) { create(:rate_card, organization:) }

      it "does not check the pricing" do
        expect(result).to be_success
      end
    end
  end

  context "with a billing_cycle credit allocation sending the ongoing_balance fields as null" do
    let(:params) do
      billing_cycle_params.merge(threshold_credits: nil, purchase_amount_cents: nil, invoice_requires_successful_payment: nil)
    end

    it "ignores them" do
      expect(result).to be_success
      expect(result.attributes).not_to include(:threshold_amount_cents, :purchase_amount_cents, :invoice_requires_successful_payment)
    end
  end

  %i[code trigger priority credit_amount product_code].each do |field|
    context "without #{field} on a billing_cycle credit allocation" do
      let(:params) { billing_cycle_params.except(field) }

      it_behaves_like "a refused request", {field => ["value_is_mandatory"]}
    end

    context "with a null #{field} on a billing_cycle credit allocation" do
      let(:params) { billing_cycle_params.merge(field => nil) }

      it_behaves_like "a refused request", {field => ["value_is_mandatory"]}
    end
  end

  %i[code product_code].each do |field|
    context "with an empty #{field}" do
      let(:params) { billing_cycle_params.merge(field => "") }

      it_behaves_like "a refused request", {field => ["value_is_mandatory"]}
    end
  end

  %i[code priority credit_amount threshold_credits purchase_amount_cents invoice_requires_successful_payment].each do |field|
    context "without #{field} on an ongoing_balance credit allocation" do
      let(:params) { ongoing_balance_params.except(field) }

      it_behaves_like "a refused request", {field => ["value_is_mandatory"]}
    end

    context "with a null #{field} on an ongoing_balance credit allocation" do
      let(:params) { ongoing_balance_params.merge(field => nil) }

      it_behaves_like "a refused request", {field => ["value_is_mandatory"]}
    end
  end

  context "with several missing fields" do
    let(:params) { ongoing_balance_params.except(:code, :priority, :purchase_amount_cents) }

    it_behaves_like "a refused request", {
      code: ["value_is_mandatory"],
      priority: ["value_is_mandatory"],
      purchase_amount_cents: ["value_is_mandatory"]
    }
  end

  context "with a product filter code alone" do
    let(:params) { billing_cycle_params.except(:product_code).merge(product_filter_code: "premium_model") }

    it_behaves_like "a refused request", {product_code: ["value_is_mandatory"]}
  end

  context "with an unknown trigger" do
    let(:params) { billing_cycle_params.merge(trigger: "weekly") }

    it_behaves_like "a refused request", {trigger: ["value_is_invalid"]}

    it "lists the allowed triggers" do
      expect(result.error.meta).to eq(trigger: {allowed_values: %w[billing_cycle ongoing_balance]})
    end
  end

  context "with the ongoing_balance fields on a billing_cycle credit allocation" do
    let(:params) do
      billing_cycle_params.merge(threshold_credits: "10", purchase_amount_cents: 0, invoice_requires_successful_payment: false)
    end

    it_behaves_like "a refused request", {
      threshold_credits: ["not_supported"],
      purchase_amount_cents: ["not_supported"],
      invoice_requires_successful_payment: ["not_supported"]
    }
  end

  context "with the billing_cycle fields on an ongoing_balance credit allocation" do
    let(:params) { ongoing_balance_params.merge(product_code: "api_calls", product_filter_code: "premium_model", billing_cycles: 3) }

    it_behaves_like "a refused request", {
      product_code: ["not_supported"],
      product_filter_code: ["not_supported"],
      billing_cycles: ["not_supported"]
    }
  end

  {
    code: {"value" => "monthly"},
    trigger: ["billing_cycle"],
    priority: "ten",
    product_code: ["api_calls"],
    product_filter_code: {"code" => "premium_model"},
    billing_cycles: 2.5,
    credit_amount: 100
  }.each do |field, value|
    context "with #{field} sent as #{value.inspect} on a billing_cycle credit allocation" do
      let(:params) { billing_cycle_params.merge(field => value) }

      it_behaves_like "a refused request", {field => ["value_is_invalid"]}
    end
  end

  {
    priority: true,
    purchase_amount_cents: 2.5,
    invoice_requires_successful_payment: "yes",
    threshold_credits: {"value" => "10"}
  }.each do |field, value|
    context "with #{field} sent as #{value.inspect} on an ongoing_balance credit allocation" do
      let(:params) { ongoing_balance_params.merge(field => value) }

      it_behaves_like "a refused request", {field => ["value_is_invalid"]}
    end
  end

  context "with values sent as strings" do
    let(:params) { ongoing_balance_params.merge(priority: "5", purchase_amount_cents: "100", invoice_requires_successful_payment: "true") }

    it "casts them" do
      expect(result).to be_success
      expect(result.attributes).to include(priority: 5, purchase_amount_cents: 100, invoice_requires_successful_payment: true)
    end

    context "with false sent as a string" do
      let(:params) { ongoing_balance_params.merge(invoice_requires_successful_payment: "false") }

      it "casts it" do
        expect(result).to be_success
        expect(result.attributes).to include(invoice_requires_successful_payment: false)
      end
    end
  end

  context "with billing_cycles above the integer column" do
    let(:params) { billing_cycle_params.merge(billing_cycles: 2**31) }

    it_behaves_like "a refused request", {billing_cycles: ["value_is_invalid"]}
  end

  context "with purchase_amount_cents above the bigint column" do
    let(:params) { ongoing_balance_params.merge(purchase_amount_cents: 2**63) }

    it_behaves_like "a refused request", {purchase_amount_cents: ["value_is_invalid"]}
  end

  context "with a credit amount finer than USD" do
    let(:params) { billing_cycle_params.merge(credit_amount: "100.005") }

    it_behaves_like "a refused request", {credit_amount: ["value_is_invalid"]}
  end

  context "with a zero credit amount" do
    let(:params) { billing_cycle_params.merge(credit_amount: "0") }

    it_behaves_like "a refused request", {credit_amount: ["value_is_invalid"]}
  end

  context "with a threshold finer than USD" do
    let(:params) { ongoing_balance_params.merge(threshold_credits: "0.001") }

    it_behaves_like "a refused request", {threshold_credits: ["value_is_invalid"]}
  end

  context "with a JPY wallet" do
    let(:currency) { "JPY" }

    context "with a credit amount in fractions of a yen" do
      let(:params) { billing_cycle_params.merge(credit_amount: "1.5") }

      it_behaves_like "a refused request", {credit_amount: ["value_is_invalid"]}
    end
  end

  context "with a KWD wallet" do
    let(:currency) { "KWD" }
    let(:params) { billing_cycle_params.merge(credit_amount: "1.005") }

    it "keeps the three decimals" do
      expect(result).to be_success
      expect(result.attributes).to include(credit_amount_cents: 1005)
    end
  end

  context "with errors in several stages" do
    let(:params) { billing_cycle_params.merge(priority: nil, credit_amount: "100.005", product_code: "unknown") }

    it_behaves_like "a refused request", {priority: ["value_is_mandatory"]}
  end

  context "with an invalid amount on an unknown product" do
    let(:params) { billing_cycle_params.merge(credit_amount: "100.005", product_code: "unknown") }

    it_behaves_like "a refused request", {credit_amount: ["value_is_invalid"]}
  end

  context "with an unknown product" do
    let(:params) { billing_cycle_params.merge(product_code: "unknown") }

    it_behaves_like "a refused request", {product_code: ["product_not_found"]}
  end

  context "with a product of another organization" do
    let(:params) { billing_cycle_params.merge(product_code: "storage") }

    before { create(:product, code: "storage") }

    it_behaves_like "a refused request", {product_code: ["product_not_found"]}
  end

  context "with an unknown product filter" do
    let(:params) { billing_cycle_params.merge(product_filter_code: "unknown") }

    it_behaves_like "a refused request", {product_filter_code: ["product_filter_not_found"]}
  end

  context "with a filter of another product" do
    let(:params) { billing_cycle_params.merge(product_code: "storage", product_filter_code: "premium_model") }

    before { create(:product, organization:, code: "storage") }

    it_behaves_like "a refused request", {product_filter_code: ["product_filter_not_found"]}
  end

  context "with a product not priced on the contract" do
    let(:rate_card) { create(:rate_card, organization:) }

    it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
  end

  context "with a product priced only through a filter" do
    let(:rate_card) { create(:rate_card, :with_filter, organization:, product:) }

    it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
  end

  context "with a product priced on another contract" do
    let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract: create(:contract, organization:, customer:)) }

    it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
  end

  context "with a product whose contract card was removed" do
    let(:rate_card) { create(:rate_card, organization:) }
    let(:removed_rate_card) { create(:rate_card, organization:, product:) }

    before do
      create(:rate_card_rate, organization:, rate_card: removed_rate_card)
      create(:contract_rate_card, organization:, contract:, rate_card: removed_rate_card, effective_date:, deleted_at: Time.current)
    end

    it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
  end

  context "with a product whose contract card has no rate" do
    let(:rate_card) { create(:rate_card, organization:) }
    let(:unpriced_rate_card) { create(:rate_card, organization:, product:) }

    before { create(:contract_rate_card, organization:, contract:, rate_card: unpriced_rate_card, effective_date:) }

    it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
  end

  context "with a product whose only rate was deleted" do
    let(:rate_attributes) { {deleted_at: Time.current} }

    it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
  end

  context "with a product whose only rate starts later" do
    let(:rate_attributes) { {effective_from: 1.month.from_now.beginning_of_day} }

    it "accepts the slice" do
      expect(result).to be_success
      expect(result.attributes).to include(product_id: product.id)
    end
  end

  context "with a product filter not priced on the contract" do
    let(:params) { billing_cycle_params.merge(product_filter_code: "premium_model") }

    it_behaves_like "a refused request", {product_filter_code: ["product_filter_not_priced"]}
  end

  context "with a contract card starting later" do
    let(:effective_date) { 1.month.from_now.to_date }

    it "accepts the slice" do
      expect(result).to be_success
      expect(result.attributes).to include(product_id: product.id)
    end
  end

  context "with a plan wallet" do
    subject(:result) { described_class.call(wallet: plan_wallet, params:) }

    let(:catalog_plan) { create(:catalog_plan, organization:, currency:) }
    let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:) }
    let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, rate_card:) }

    before { plan_rate_card }

    it "returns the columns of a billing_cycle product credit allocation" do
      expect(result).to be_success
      expect(result.attributes).to eq(
        code: "monthly_credits",
        trigger: "billing_cycle",
        product_id: product.id,
        product_filter_id: nil,
        credit_amount_cents: 10_000,
        billing_cycles: nil,
        priority: 10
      )
    end

    context "with a product filter credit allocation" do
      let(:params) { billing_cycle_params.merge(product_filter_code: "premium_model") }
      let(:rate_card) { create(:rate_card, organization:, product:, product_filter:) }

      it "returns the filter as its only source" do
        expect(result).to be_success
        expect(result.attributes).to include(product_id: nil, product_filter_id: product_filter.id)
      end
    end

    context "with an ongoing_balance credit allocation" do
      let(:params) { ongoing_balance_params }

      it "accepts a zero threshold" do
        expect(result).to be_success
        expect(result.attributes).to include(threshold_amount_cents: 0)
      end
    end

    context "with a product priced only through a filter" do
      let(:rate_card) { create(:rate_card, :with_filter, organization:, product:) }

      it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
    end

    context "with a product filter not priced on the plan" do
      let(:params) { billing_cycle_params.merge(product_filter_code: "premium_model") }

      it_behaves_like "a refused request", {product_filter_code: ["product_filter_not_priced"]}
    end

    context "with a product priced only on another plan" do
      let(:plan_rate_card) { create(:plan_rate_card, organization:, rate_card:) }

      it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
    end

    context "with a product priced on a contract only" do
      let(:plan_rate_card) { nil }

      it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
    end

    context "with a removed plan card" do
      let(:plan_rate_card) { create(:plan_rate_card, organization:, catalog_plan:, rate_card:, deleted_at: Time.current) }

      it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
    end

    context "with a plan card whose only rate was deleted" do
      let(:rate_attributes) { {deleted_at: Time.current} }

      it_behaves_like "a refused request", {product_code: ["product_not_priced"]}
    end

    context "with a plan card whose only rate starts later" do
      let(:rate_attributes) { {effective_from: 1.month.from_now.beginning_of_day} }

      it "accepts the slice" do
        expect(result).to be_success
        expect(result.attributes).to include(product_id: product.id)
      end
    end

    context "with a JPY plan wallet" do
      let(:currency) { "JPY" }
      let(:params) { billing_cycle_params.merge(credit_amount: "1.5") }

      it_behaves_like "a refused request", {credit_amount: ["value_is_invalid"]}
    end

    context "with a KWD plan wallet" do
      let(:currency) { "KWD" }
      let(:params) { billing_cycle_params.merge(credit_amount: "1.005") }

      it "keeps the three decimals" do
        expect(result).to be_success
        expect(result.attributes).to include(credit_amount_cents: 1005)
      end
    end

    context "with a USD plan wallet" do
      let(:params) { billing_cycle_params.merge(credit_amount: "100.005") }

      it_behaves_like "a refused request", {credit_amount: ["value_is_invalid"]}
    end
  end

  context "with a credit allocation to update" do
    subject(:result) { described_class.call(wallet: catalog_wallet, params:, credit_allocation:) }

    let(:credit_allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, billing_cycles: 6, priority: 5)
    end
    let(:params) { {priority: 20} }

    it "returns only the sent fields" do
      expect(result).to be_success
      expect(result.attributes).to eq(priority: 20)
    end

    context "with a new credit amount" do
      let(:params) { {credit_amount: "50.5"} }

      it "returns it in cents" do
        expect(result.attributes).to eq(credit_amount_cents: 5050)
      end
    end

    context "with billing_cycles sent as null" do
      let(:params) { {billing_cycles: nil} }

      it "returns them as unlimited" do
        expect(result).to be_success
        expect(result.attributes).to eq(billing_cycles: nil)
      end
    end

    context "with the source fields sent" do
      let(:params) { {code: "other", trigger: "ongoing_balance", product_code: "unknown", product_filter_code: "unknown", priority: 20} }

      it "ignores them" do
        expect(result).to be_success
        expect(result.attributes).to eq(priority: 20)
      end
    end

    context "with a product no longer priced on the contract" do
      let(:rate_card) { create(:rate_card, organization:) }
      let(:params) { {credit_amount: "10"} }

      it "does not check the pricing" do
        expect(result).to be_success
        expect(result.attributes).to eq(credit_amount_cents: 1000)
      end
    end

    context "with a null credit amount" do
      let(:params) { {credit_amount: nil} }

      it_behaves_like "a refused request", {credit_amount: ["value_is_mandatory"]}
    end

    context "with a null priority" do
      let(:params) { {priority: nil} }

      it_behaves_like "a refused request", {priority: ["value_is_mandatory"]}
    end

    context "with an ongoing_balance field" do
      let(:params) { {threshold_credits: "10"} }

      it_behaves_like "a refused request", {threshold_credits: ["not_supported"]}
    end

    context "with an ongoing_balance credit allocation" do
      let(:credit_allocation) { create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:) }
      let(:params) { {threshold_credits: "5", purchase_amount_cents: 100, invoice_requires_successful_payment: false} }

      it "returns the sent fields of its trigger" do
        expect(result).to be_success
        expect(result.attributes).to eq(threshold_amount_cents: 500, purchase_amount_cents: 100, invoice_requires_successful_payment: false)
      end

      context "with a null threshold" do
        let(:params) { {threshold_credits: nil} }

        it_behaves_like "a refused request", {threshold_credits: ["value_is_mandatory"]}
      end

      context "with a null purchase amount" do
        let(:params) { {purchase_amount_cents: nil} }

        it_behaves_like "a refused request", {purchase_amount_cents: ["value_is_mandatory"]}
      end

      context "with a null invoice_requires_successful_payment" do
        let(:params) { {invoice_requires_successful_payment: nil} }

        it_behaves_like "a refused request", {invoice_requires_successful_payment: ["value_is_mandatory"]}
      end

      context "with billing cycles" do
        let(:params) { {billing_cycles: 3} }

        it_behaves_like "a refused request", {billing_cycles: ["not_supported"]}
      end
    end

    context "with a plan credit allocation" do
      subject(:result) { described_class.call(wallet: plan_wallet, params:, credit_allocation:) }

      let(:catalog_plan) { create(:catalog_plan, organization:, currency:) }
      let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:) }
      let(:credit_allocation) { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_credits") }
      let(:params) { {code: "renamed_credits", priority: 20} }

      it "returns the code with the sent fields" do
        expect(result).to be_success
        expect(result.attributes).to eq(code: "renamed_credits", priority: 20)
      end

      context "without code" do
        let(:params) { {priority: 20} }

        it "returns only the sent fields" do
          expect(result).to be_success
          expect(result.attributes).to eq(priority: 20)
        end
      end

      context "with the immutable fields sent" do
        let(:params) { {trigger: "ongoing_balance", product_code: "unknown", product_filter_code: "unknown", priority: 20} }

        it "ignores them" do
          expect(result).to be_success
          expect(result.attributes).to eq(priority: 20)
        end
      end

      context "with a null code" do
        let(:params) { {code: nil} }

        it_behaves_like "a refused request", {code: ["value_is_mandatory"]}
      end

      context "with an empty code" do
        let(:params) { {code: ""} }

        it_behaves_like "a refused request", {code: ["value_is_mandatory"]}
      end

      context "with a code that is not a string" do
        let(:params) { {code: 123} }

        it_behaves_like "a refused request", {code: ["value_is_invalid"]}
      end
    end
  end
end
