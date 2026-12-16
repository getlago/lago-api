# frozen_string_literal: true

require "rails_helper"

describe Api::V2::PlanWalletsController do
  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }
  let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "ai_credits", currency: "USD", priority: 10) }
  let(:flat_keys) do
    %i[
      lago_id plan_code code name invoice_display_name currency tax_application priority scope
      top_up_min_amount_cents top_up_max_amount_cents created_at updated_at deleted_at
    ]
  end

  shared_examples "requires the catalog_wallets flag" do
    context "when the organization is not on catalog wallets" do
      let(:feature_flags) { %w[product_catalog] }

      it "returns a forbidden error" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "feature_unavailable", details: [])
      end
    end
  end

  describe "GET /api/v2/plans/:plan_code/wallets" do
    subject { get_with_token(organization, "/api/v2/plans/#{plan_code}/wallets") }

    let(:plan_code) { catalog_plan.code }

    before do
      plan_wallet
      create(:plan_wallet, organization:)
      create(:plan_wallet, organization:, catalog_plan:, deleted_at: Time.current)
    end

    include_examples "requires API permission", "plan_wallet", "read"
    include_examples "requires the catalog_wallets flag"

    it "returns the plan's kept wallet templates only" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:plan_wallets].map { it[:lago_id] }).to eq([plan_wallet.id])
      expect(json[:plan_wallets].sole.keys).to eq(flat_keys)
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    context "when another organization has a plan with the same code" do
      let(:other_plan) { create(:catalog_plan, organization: create(:organization), code: "pro") }

      before { create(:plan_wallet, organization: other_plan.organization, catalog_plan: other_plan, code: "foreign") }

      it "leaves its wallet templates out" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallets].map { it[:code] }).to eq(["ai_credits"])
      end
    end

    context "when wallet templates have selectors", :bullet do
      let(:other_plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "support_credits", currency: "USD", priority: 20) }

      before do
        product = create(:product, organization:, code: "api_calls")

        [plan_wallet, other_plan_wallet].each do |wallet|
          create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: wallet, created_at: 3.minutes.ago)
          create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: wallet, selector_type: "product", fee_type: nil, product:,
            created_at: 2.minutes.ago)
          create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: wallet, selector_type: "product_filters", fee_type: nil,
            product_filter: create(:product_filter, organization:, product:, code: "premium_#{wallet.code}"), created_at: 1.minute.ago)
        end
      end

      it "renders their scopes without a query per wallet template or selector" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallets].to_h { [it[:code], it[:scope]] }).to eq(
          "ai_credits" => [
            {type: "contract", fee_types: ["metered"]},
            {type: "contract", product_code: "api_calls", with_product_filters: false},
            {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_ai_credits"]}
          ],
          "support_credits" => [
            {type: "contract", fee_types: ["metered"]},
            {type: "contract", product_code: "api_calls", with_product_filters: false},
            {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_support_credits"]}
          ]
        )
      end
    end

    context "when the plan does not exist" do
      let(:plan_code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan")
      end
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :plan_wallets, model: PlanWallet do
      let(:paginated_path) { "/api/v2/plans/#{catalog_plan.code}/wallets" }
      let(:create_paginated_record) { ->(created_at) { create(:plan_wallet, organization:, catalog_plan:, created_at:) } }
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :plan_wallets do
      let(:filtered_path) { "/api/v2/plans/#{catalog_plan.code}/wallets" }
      let(:create_filtered_record) { ->(created_at) { create(:plan_wallet, organization:, catalog_plan:, created_at:) } }
    end
  end

  describe "GET /api/v2/plans/:plan_code/wallets/:code" do
    subject { get_with_token(organization, "/api/v2/plans/#{plan_code}/wallets/#{code}", query) }

    let(:plan_code) { catalog_plan.code }
    let(:code) { plan_wallet.code }
    let(:query) { {} }

    include_examples "requires API permission", "plan_wallet", "read"
    include_examples "requires the catalog_wallets flag"

    it "returns the wallet template" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:plan_wallet]).to include(
        lago_id: plan_wallet.id, plan_code: "pro", code: "ai_credits", currency: "USD",
        tax_application: "tax_on_consumption", priority: 10, scope: [], deleted_at: nil
      )
      expect(json[:plan_wallet].keys).to eq(flat_keys)
    end

    %w[applied_rate_cards entitlements].each do |other_resource|
      context "when the wallet template is coded #{other_resource}" do
        let(:code) { create(:plan_wallet, organization:, catalog_plan:, code: other_resource, currency: "USD").code }

        it "returns the wallet template" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:plan_wallet]).to include(plan_code: "pro", code: other_resource)
        end
      end
    end

    context "when the wallet template has selectors", :bullet do
      before do
        product = create(:product, organization:, code: "api_calls")
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product", fee_type: nil, product:,
          created_at: 3.minutes.ago)
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product", fee_type: nil,
          product: create(:product, organization:, code: "storage"), with_product_filters: true, created_at: 2.minutes.ago)
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product_filters", fee_type: nil,
          product_filter: create(:product_filter, organization:, product:, code: "premium_model"), created_at: 1.minute.ago)
      end

      it "renders its scope without a query per selector" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet][:scope]).to eq([
          {type: "contract", product_code: "api_calls", with_product_filters: false},
          {type: "contract", product_code: "storage", with_product_filters: true},
          {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
        ])
      end
    end

    context "with the taxes and metadata expansions" do
      let(:query) { {expands: %w[taxes metadata]} }
      let(:tax) { create(:tax, organization:, code: "vat_20") }

      before do
        create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet:, tax:)
        create(:item_metadata, organization:, owner: plan_wallet, value: {"team" => "growth"})
      end

      it "embeds them" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet].keys).to eq(flat_keys + %i[taxes metadata])
        expect(json[:plan_wallet][:taxes].map { it[:code] }).to eq(["vat_20"])
        expect(json[:plan_wallet][:metadata]).to eq(team: "growth")
      end
    end

    context "with the credit_allocations expansion", :bullet do
      let(:query) { {expands: %w[credit_allocations]} }
      let(:product) { create(:product, organization:, code: "api_calls") }
      let(:monthly_allocation) do
        create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_credits", billing_cycles: 3,
          created_at: 2.days.ago)
      end
      let(:storage_allocation) do
        create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "storage_credits", created_at: 3.days.ago)
      end
      let(:refill_allocation) do
        create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "top_up", created_at: 1.day.ago)
      end
      let(:deleted_allocation) do
        create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "old_credits", deleted_at: Time.current)
      end
      let(:other_wallet_allocation) do
        create(:plan_wallet_credit_allocation, organization:, plan_wallet: create(:plan_wallet, organization:, catalog_plan:, code: "other"),
          product:, code: "other_credits")
      end
      let(:allocations) { [storage_allocation, monthly_allocation, refill_allocation, deleted_allocation, other_wallet_allocation] }

      before { allocations }

      it "embeds the kept credit allocations in the plan shape as the credit allocation endpoint lists them" do
        subject
        expanded = json[:plan_wallet]

        expect(response).to have_http_status(:success)
        expect(expanded.keys).to eq(flat_keys + [:credit_allocations])
        expect(expanded[:credit_allocations].map { it.slice(:code, :plan_code, :lago_wallet_id, :billing_cycles) }).to eq([
          {code: "top_up", plan_code: "pro", lago_wallet_id: plan_wallet.id, billing_cycles: nil},
          {code: "monthly_credits", plan_code: "pro", lago_wallet_id: plan_wallet.id, billing_cycles: 3},
          {code: "storage_credits", plan_code: "pro", lago_wallet_id: plan_wallet.id, billing_cycles: nil}
        ])
        expect(expanded[:credit_allocations].first.keys).not_to include(:granted_billing_cycles, :remaining_billing_cycles, :external_contract_id)

        get_with_token(organization, "/api/v2/plans/#{plan_code}/wallets/#{code}/credit_allocations")

        expect(expanded[:credit_allocations]).to eq(json[:credit_allocations])
      end

      it "reads the credit allocations and their products once, whatever their number" do
        statements = capture_sql { subject }

        expect(response).to have_http_status(:success)
        expect(statements.grep(/FROM "plan_wallet_credit_allocations"/).size).to eq(1)
        expect(statements.grep(/FROM "products"/).size).to eq(1)
      end

      context "when the wallet template has no credit allocations" do
        let(:allocations) { [] }

        it "embeds an empty list" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:plan_wallet][:credit_allocations]).to eq([])
        end
      end
    end

    context "when it does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end

    context "when it belongs to another plan" do
      let(:code) { create(:plan_wallet, organization:, code: "other").code }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end

    context "when it is deleted" do
      let(:code) { create(:plan_wallet, organization:, catalog_plan:, code: "old", deleted_at: Time.current).code }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end

    context "when the plan does not exist" do
      let(:plan_code) { "unknown" }

      it "returns a not found error on the wallet template" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end

    context "when it belongs to a plan of another organization with the same code" do
      let(:other_plan) { create(:catalog_plan, organization: create(:organization), code: "pro") }
      let(:code) { create(:plan_wallet, organization: other_plan.organization, catalog_plan: other_plan, code: "foreign").code }

      before { catalog_plan }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end
  end

  describe "POST /api/v2/plans/:plan_code/wallets" do
    subject { post_with_token(organization, "/api/v2/plans/#{plan_code}/wallets", {plan_wallet: create_params}) }

    let(:plan_code) { catalog_plan.code }
    let(:product) { create(:product, organization:, code: "api_calls") }
    let(:create_params) do
      {
        code: "ai_credits",
        name: "AI credits",
        invoice_display_name: "Prepaid credits",
        currency: "USD",
        tax_application: "tax_on_purchase",
        tax_codes: ["vat_20"],
        scope: scope_entries,
        priority: 10,
        top_up_min_amount_cents: 1000,
        top_up_max_amount_cents: 50_000,
        metadata: {team: "growth"}
      }
    end
    let(:scope_entries) do
      [
        {type: "contract", fee_types: ["metered"]},
        {type: "contract", product_code: "api_calls", with_product_filters: true},
        {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
      ]
    end

    before do
      create(:tax, organization:, code: "vat_20")
      create(:product_filter, organization:, product:, code: "premium_model")
    end

    include_examples "requires API permission", "plan_wallet", "write"
    include_examples "requires the catalog_wallets flag"

    it "adds the wallet template to the plan" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:plan_wallet]).to include(
        plan_code: "pro",
        code: "ai_credits",
        name: "AI credits",
        invoice_display_name: "Prepaid credits",
        currency: "USD",
        tax_application: "tax_on_purchase",
        priority: 10,
        scope: [
          {type: "contract", fee_types: ["metered"]},
          {type: "contract", product_code: "api_calls", with_product_filters: true},
          {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
        ],
        top_up_min_amount_cents: 1000,
        top_up_max_amount_cents: 50_000,
        deleted_at: nil
      )
      expect(json[:plan_wallet].keys).to eq(flat_keys)
      expect(catalog_plan.wallets.sole).to have_attributes(id: json[:plan_wallet][:lago_id], taxes: [Tax.find_by(code: "vat_20")])
      expect(catalog_plan.wallets.sole.metadata.value).to eq({"team" => "growth"})
    end

    context "when a product entry leaves the filters flag out or off" do
      let(:scope_entries) do
        [{type: "contract", product_code: "api_calls"}, {type: "contract", product_code: product2.code, with_product_filters: false}]
      end
      let(:product2) { create(:product, organization:) }

      it "selects the products without their filters" do
        subject

        expect(json[:plan_wallet][:scope]).to eq([
          {type: "contract", product_code: "api_calls", with_product_filters: false},
          {type: "contract", product_code: product2.code, with_product_filters: false}
        ])
      end
    end

    context "when the plan does not exist" do
      let(:plan_code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan")
      end
    end

    [["a string", "ai_credits"], ["a list", [{code: "ai_credits"}]]].each do |description, root|
      context "when the plan_wallet root is #{description}" do
        let(:create_params) { root }

        it "returns a missing parameter error and adds nothing" do
          expect { subject }.not_to change(PlanWallet, :count)

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "plan_wallet", meta: {}}])
        end
      end
    end

    context "when a tax does not exist" do
      let(:create_params) { super().merge(tax_codes: ["unknown"]) }

      it "returns a not found error and adds nothing" do
        expect { subject }.not_to change(PlanWallet, :count)

        expect(response).to be_v2_not_found_error("tax")
      end
    end

    context "with a rate amount" do
      let(:create_params) { super().merge(rate_amount: "1.0") }

      it "ignores it" do
        expect { subject }.to change(PlanWallet, :count).by(1)

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet].keys).to eq(flat_keys)
      end
    end

    context "with several entries of each kind" do
      let(:scope_entries) do
        [
          {type: "contract", product_code: "api_calls", with_product_filters: true},
          {type: "contract", product_code: "storage"},
          {type: "contract", product_code: "api_calls", product_filter_codes: %w[premium_model basic_model premium_model]},
          {type: "contract", product_code: "storage", product_filter_codes: ["region"]},
          {type: "contract", fee_types: %w[metered fixed]},
          {type: "contract", fee_types: ["metered"]}
        ]
      end
      let(:normalized_scope) do
        [
          {type: "contract", product_code: "api_calls", with_product_filters: true},
          {type: "contract", product_code: "storage", with_product_filters: false},
          {type: "contract", product_code: "api_calls", product_filter_codes: %w[premium_model basic_model]},
          {type: "contract", product_code: "storage", product_filter_codes: ["region"]},
          {type: "contract", fee_types: %w[metered fixed]}
        ]
      end

      before do
        storage = create(:product, organization:, code: "storage")
        create(:product_filter, organization:, product: storage, code: "region")
        create(:product_filter, organization:, product:, code: "basic_model")
      end

      it "stores each target once and renders the normalized scope" do
        expect { subject }.to change(CatalogWalletSelector, :count).by(7)

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet][:scope]).to eq(normalized_scope)
      end

      it "renders the same scope on show and index" do
        subject

        get_with_token(organization, "/api/v2/plans/pro/wallets/ai_credits")
        expect(json[:plan_wallet][:scope]).to eq(normalized_scope)

        get_with_token(organization, "/api/v2/plans/pro/wallets")
        expect(json[:plan_wallets].sole[:scope]).to eq(normalized_scope)
      end
    end

    context "when the scope is empty" do
      let(:scope_entries) { [] }

      it "leaves the wallet open to every fee" do
        expect { subject }.not_to change(CatalogWalletSelector, :count)

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet][:scope]).to eq([])
      end
    end

    context "when the scope is left out" do
      let(:create_params) { super().except(:scope) }

      it "leaves the wallet open to every fee" do
        expect { subject }.not_to change(CatalogWalletSelector, :count)

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet][:scope]).to eq([])
      end
    end

    context "when the scope is null" do
      let(:scope_entries) { nil }

      it "leaves the wallet open to every fee" do
        expect { subject }.not_to change(CatalogWalletSelector, :count)

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet][:scope]).to eq([])
      end
    end

    context "with nested credit allocations" do
      let(:rate_card) { create(:rate_card, organization:, product:) }
      let(:billing_cycle_params) do
        {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", credit_amount: "100", priority: 10, rate_amount: "1.0"}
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
      let(:create_params) { super().merge(credit_allocations:) }

      before do
        create(:rate_card_rate, organization:, rate_card:)
        create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
      end

      it "adds the wallet template with its credit allocations and renders the wallet template alone" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet].keys).to eq(flat_keys)
        expect(catalog_plan.wallets.sole.credit_allocations.map { [it.code, it.credit_amount_cents, it.threshold_amount_cents] })
          .to match_array([["monthly_credits", 10_000, nil], ["top_up", 5_000, 0]])
      end

      context "when a credit allocation has an unknown key" do
        before { allow(PlanWallets::CreateService).to receive(:call).and_call_original }

        it "passes each credit allocation to the service without it" do
          subject

          expect(PlanWallets::CreateService).to have_received(:call).with(
            catalog_plan:,
            params: hash_including("credit_allocations" => [billing_cycle_params.except(:rate_amount).stringify_keys, ongoing_balance_params.stringify_keys])
          )
        end
      end

      context "when a credit allocation has too many decimals" do
        let(:ongoing_balance_params) { super().merge(credit_amount: "100.005") }

        it "returns a validation error on that credit allocation and adds nothing" do
          expect { subject }.not_to change { [PlanWallet.count, PlanWalletCreditAllocation.count] }

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "credit_allocations[1].credit_amount", meta: {}}])
        end
      end

      context "when the plan does not price the product" do
        let(:billing_cycle_params) { super().merge(product_code: create(:product, organization:).code) }

        it "returns a validation error on the product of that credit allocation and adds nothing" do
          expect { subject }.not_to change { [PlanWallet.count, PlanWalletCreditAllocation.count] }

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "product_not_priced", field: "credit_allocations[0].product_code", meta: {}}])
        end
      end

      context "with two ongoing_balance credit allocations" do
        let(:credit_allocations) { [ongoing_balance_params, ongoing_balance_params.merge(code: "second_top_up")] }

        it "returns a validation error on the trigger of the second credit allocation and adds nothing" do
          expect { subject }.not_to change { [PlanWallet.count, PlanWalletCreditAllocation.count] }

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_already_exist", field: "credit_allocations[1].trigger", meta: {}}])
        end
      end

      context "with a null list" do
        let(:credit_allocations) { nil }

        it "adds the wallet template without credit allocations" do
          expect { subject }.to change(PlanWallet, :count).by(1)

          expect(response).to have_http_status(:success)
          expect(PlanWalletCreditAllocation.count).to eq(0)
        end
      end

      context "with a null element" do
        let(:credit_allocations) { [nil] }

        it "adds the wallet template without credit allocations" do
          expect { subject }.to change(PlanWallet, :count).by(1)

          expect(response).to have_http_status(:success)
          expect(PlanWalletCreditAllocation.count).to eq(0)
        end
      end
    end

    describe "validations" do
      [
        ["a priority below 1", {priority: 0}, "value_is_out_of_range", "priority", {min: 1}],
        ["a priority above 50", {priority: 51}, "value_is_out_of_range", "priority", {max: 50}],
        ["a priority that is not a number", {priority: "high"}, "value_is_invalid", "priority"],
        ["a currency other than the plan's", {currency: "EUR"}, "currency_does_not_match", "currency"],
        ["tax codes that are not a list", {tax_codes: "vat_20"}, "value_is_invalid", "tax_codes"],
        ["metadata that is not an object", {metadata: "growth"}, "value_is_invalid", "metadata"],
        ["a metadata value that is not a string", {metadata: {seats: 5}}, "value_is_invalid", "metadata"],
        ["an unknown tax application", {tax_application: "tax_free"}, "value_is_invalid", "tax_application", {allowed_values: %w[tax_on_consumption tax_on_purchase]}],
        ["a negative top-up minimum", {top_up_min_amount_cents: -1}, "value_is_out_of_range", "top_up_min_amount_cents", {min: 0}],
        ["a fractional top-up maximum", {top_up_max_amount_cents: 60_000.5}, "value_is_invalid", "top_up_max_amount_cents"],
        ["a top-up minimum above the maximum", {top_up_min_amount_cents: 50_001}, "value_is_out_of_range", "top_up_max_amount_cents", {min: 50_001}],
        ["a scope that is not a list", {scope: {type: "contract", fee_types: ["fixed"]}}, "value_is_invalid", "scope"],
        ["an entry that is not an object", {scope: ["metered"]}, "value_is_invalid", "scope[0]"],
        ["an entry of another type", {scope: [{type: "plan", fee_types: ["fixed"]}]}, "value_is_invalid", "scope[0].type", {allowed_values: ["contract"]}],
        ["an entry without a target", {scope: [{type: "contract"}]}, "value_is_mandatory", "scope[0].product_code"],
        ["filter codes without a product", {scope: [{type: "contract", product_filter_codes: ["premium_model"]}]}, "value_is_mandatory", "scope[0].product_code"],
        ["filter codes with the filters flag", {scope: [{type: "contract", product_code: "api_calls", with_product_filters: false, product_filter_codes: ["premium_model"]}]}, "value_is_invalid", "scope[0].with_product_filters"],
        ["an empty list of filter codes", {scope: [{type: "contract", product_code: "api_calls", product_filter_codes: []}]}, "value_is_invalid", "scope[0].product_filter_codes"],
        ["fee types with a product", {scope: [{type: "contract", fee_types: ["fixed"], product_code: "api_calls"}]}, "value_is_invalid", "scope[0].fee_types"],
        ["an empty list of fee types", {scope: [{type: "contract", fee_types: []}]}, "value_is_invalid", "scope[0].fee_types"],
        ["an unknown fee type", {scope: [{type: "contract", fee_types: ["usage"]}]}, "value_is_invalid", "scope[0].fee_types", {allowed_values: %w[fixed metered]}],
        ["a product that does not exist", {scope: [{type: "contract", fee_types: ["metered"]}, {type: "contract", product_code: "unknown"}]}, "product_not_found", "scope[1].product_code"],
        ["a product filter that does not exist", {scope: [{type: "contract", product_code: "api_calls", product_filter_codes: ["unknown"]}]}, "product_filter_not_found", "scope[0].product_filter_codes"],
        ["credit allocations that are a string", {credit_allocations: "monthly"}, "value_is_invalid", "credit_allocations"],
        ["credit allocations that are an object", {credit_allocations: {code: "monthly"}}, "value_is_invalid", "credit_allocations"],
        ["a credit allocation that is not an object", {credit_allocations: ["monthly"]}, "value_is_invalid", "credit_allocations[0]"]
      ].each do |description, overrides, code, field, meta|
        context "with #{description}" do
          let(:create_params) { super().merge(overrides) }

          it "returns a validation error on #{field} and adds nothing" do
            expect { subject }.not_to change { [PlanWallet.count, PlanWalletCreditAllocation.count, CatalogWalletSelector.count, CatalogWalletAppliedTax.count] }

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:code]).to eq("validation_errors")
            expect(json[:details]).to eq([{code:, field:, meta: meta || {}}])
          end
        end
      end

      context "with a code the plan already uses" do
        before { plan_wallet }

        it "returns a validation error on code" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{code: "value_already_exist", field: "code", meta: {}}])
        end
      end
    end
  end

  describe "PUT /api/v2/plans/:plan_code/wallets/:code" do
    subject { put_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/wallets/#{code}", {plan_wallet: update_params}) }

    let(:code) { plan_wallet.code }
    let(:update_params) { {code: "credits", priority: 20, scope: [{type: "contract", fee_types: ["fixed"]}]} }

    include_examples "requires API permission", "plan_wallet", "write"
    include_examples "requires the catalog_wallets flag"

    it "updates the wallet template" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:plan_wallet]).to include(
        lago_id: plan_wallet.id, code: "credits", priority: 20, scope: [{type: "contract", fee_types: ["fixed"]}]
      )
    end

    context "when the wallet template has selectors", :bullet do
      let(:update_params) { {priority: 20} }

      before do
        product = create(:product, organization:, code: "api_calls")
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product_filters", fee_type: nil,
          product_filter: create(:product_filter, organization:, product:, code: "premium_model"), created_at: 3.minutes.ago)
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product", fee_type: nil, product:,
          created_at: 2.minutes.ago)
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product", fee_type: nil,
          product: create(:product, organization:, code: "storage"), created_at: 1.minute.ago)
      end

      it "renders its scope without a query per selector" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet][:scope]).to eq([
          {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]},
          {type: "contract", product_code: "api_calls", with_product_filters: false},
          {type: "contract", product_code: "storage", with_product_filters: false}
        ])
      end
    end

    context "when the wallet already has selectors" do
      let(:update_params) do
        {scope: [{type: "contract", fee_types: ["fixed"]}, {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}]}
      end
      let(:product) { create(:product, organization:, code: "api_calls") }
      let(:kept_selector) { create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, fee_type: "fixed", created_at: 2.minutes.ago) }
      let(:removed_selector) do
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, selector_type: "product", fee_type: nil, product:, created_at: 1.minute.ago)
      end

      before do
        create(:product_filter, organization:, product:, code: "premium_model")
        kept_selector
        removed_selector
      end

      it "replaces the targets and keeps the unchanged ones" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet][:scope]).to eq([
          {type: "contract", fee_types: ["fixed"]},
          {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
        ])
        expect(plan_wallet.selectors.reload.map(&:selector_type)).to match_array(%w[fee_type product_filters])
        expect(plan_wallet.selectors).to include(kept_selector)
        expect(CatalogWalletSelector.where(id: removed_selector.id)).to be_empty
      end

      context "when the scope is empty" do
        let(:update_params) { {scope: []} }

        it "removes every selector" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:plan_wallet][:scope]).to eq([])
          expect(plan_wallet.selectors.reload).to be_empty
        end
      end

      [
        ["left out", {priority: 20}],
        ["null", {priority: 20, scope: nil}]
      ].each do |description, params|
        context "when the scope is #{description}" do
          let(:update_params) { params }

          it "keeps the selectors" do
            subject

            expect(response).to have_http_status(:success)
            expect(json[:plan_wallet]).to include(priority: 20, scope: [
              {type: "contract", fee_types: ["fixed"]},
              {type: "contract", product_code: "api_calls", with_product_filters: false}
            ])
            expect(plan_wallet.selectors.reload.map(&:id)).to match_array([kept_selector.id, removed_selector.id])
          end
        end
      end

      context "when the scope is not a list" do
        let(:update_params) { {scope: "metered"} }

        it "returns a validation error on scope and keeps the selectors" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{code: "value_is_invalid", field: "scope", meta: {}}])
          expect(plan_wallet.selectors.reload.map(&:id)).to match_array([kept_selector.id, removed_selector.id])
        end
      end
    end

    context "with a null metadata" do
      let(:update_params) { {metadata: nil} }

      before { create(:item_metadata, organization:, owner: plan_wallet, value: {"team" => "growth"}) }

      it "removes the metadata of the wallet template" do
        subject

        expect(response).to have_http_status(:success)
        expect(plan_wallet.reload.metadata).to be_nil
      end
    end

    context "when the plan has a contract with its own copy of the wallet" do
      let(:contract) { create(:contract, organization:, catalog_plan:) }
      let(:catalog_wallet) { create(:catalog_wallet, organization:, contract:, customer: contract.customer, code: "ai_credits", priority: 10) }
      let(:update_params) { {priority: 20, tax_application: "tax_on_purchase"} }

      before { catalog_wallet }

      it "updates the template and leaves the contract's wallet unchanged" do
        expect { subject }.not_to change { catalog_wallet.reload.attributes }

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet]).to include(priority: 20, tax_application: "tax_on_purchase")
      end

      context "when the code changes" do
        let(:update_params) { {code: "credits"} }

        it "returns a validation error on code" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{code: "plan_locked", field: "code", meta: {}}])
          expect(plan_wallet.reload.code).to eq("ai_credits")
        end
      end
    end

    context "with credit allocations" do
      let(:update_params) { {priority: 20, credit_allocations: [{code: "top_up", trigger: "ongoing_balance", credit_amount: "50", priority: 1}]} }

      it "updates the wallet template without them" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet]).to include(lago_id: plan_wallet.id, priority: 20)
        expect(PlanWalletCreditAllocation.count).to eq(0)
      end

      context "when the wallet template has credit allocations" do
        before { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, code: "monthly_credits") }

        it "leaves them unchanged" do
          expect { subject }.not_to change { plan_wallet.credit_allocations.reload.map(&:attributes) }

          expect(response).to have_http_status(:success)
          expect(plan_wallet.credit_allocations.reload.map(&:code)).to eq(["monthly_credits"])
        end
      end
    end

    context "with a rate amount" do
      let(:update_params) { {rate_amount: "1.0", priority: 20} }

      it "ignores it" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet]).to include(lago_id: plan_wallet.id, priority: 20)
        expect(json[:plan_wallet].keys).to eq(flat_keys)
      end
    end

    [["a string", "ai_credits"], ["a list", [{priority: 20}]]].each do |description, root|
      context "when the plan_wallet root is #{description}" do
        let(:update_params) { root }

        it "returns a missing parameter error and changes nothing" do
          expect { subject }.not_to change { plan_wallet.reload.attributes }

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "plan_wallet", meta: {}}])
        end
      end
    end

    context "when it does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end
  end

  describe "DELETE /api/v2/plans/:plan_code/wallets/:code" do
    subject { delete_with_token(organization, "/api/v2/plans/#{catalog_plan.code}/wallets/#{code}") }

    let(:code) { plan_wallet.code }

    include_examples "requires API permission", "plan_wallet", "write"
    include_examples "requires the catalog_wallets flag"

    it "soft deletes the wallet template" do
      freeze_time do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:plan_wallet]).to include(lago_id: plan_wallet.id, deleted_at: Time.current.iso8601(6))
        expect(catalog_plan.wallets).to be_empty
      end
    end

    context "when the plan has a contract with its own copy of the wallet" do
      let(:contract) { create(:contract, organization:, catalog_plan:) }
      let(:catalog_wallet) { create(:catalog_wallet, organization:, contract:, customer: contract.customer, code: "ai_credits") }

      before { catalog_wallet }

      it "deletes the template and keeps the contract's wallet" do
        subject

        expect(response).to have_http_status(:success)
        expect(catalog_wallet.reload).to be_kept
      end
    end

    context "when it does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end
  end
end
