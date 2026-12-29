# frozen_string_literal: true

require "rails_helper"

describe Api::V2::ContractWalletsController do
  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:customer) { create(:customer, organization:, external_id: "acme", currency: "USD") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:contract_wallet) do
    create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", currency: "USD", priority: 10,
      balance_cents: 43_000, ongoing_balance_cents: 41_500, last_ongoing_balance_sync_at:)
  end
  let(:last_ongoing_balance_sync_at) { nil }
  let(:flat_keys) do
    %i[
      lago_id lago_contract_id external_contract_id contract_code external_customer_id code name invoice_display_name
      currency tax_application priority scope top_up_min_amount_cents top_up_max_amount_cents balance_cents
      ongoing_balance_cents credits_balance credits_ongoing_balance last_ongoing_balance_sync_at terminated_at created_at
      updated_at deleted_at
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

  shared_examples "refuses an ended contract" do
    context "when the contract has ended" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

      before { contract_wallet }

      it "returns a forbidden error and changes nothing" do
        expect { subject }.not_to change { CatalogWallet.unscoped.order(:id).map(&:attributes) }

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "contract_not_live", details: [])
      end
    end
  end

  describe "GET /api/v2/contracts/:external_id/wallets" do
    subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/wallets") }

    let(:external_id) { contract.external_id }

    before do
      contract_wallet
      create(:catalog_wallet, organization:)
      create(:catalog_wallet, organization:, customer:, contract:, deleted_at: Time.current)
    end

    include_examples "requires API permission", "contract_wallet", "read"
    include_examples "requires the catalog_wallets flag"

    it "returns the contract's kept wallets only" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:contract_wallets].map { it[:lago_id] }).to eq([contract_wallet.id])
      expect(json[:contract_wallets].sole.keys).to eq(flat_keys)
      expect(json[:contract_wallets].sole).to include(
        balance_cents: 43_000, ongoing_balance_cents: 43_000, credits_balance: "430.00", credits_ongoing_balance: "430.00"
      )
      expect(json[:meta]).to eq(next_cursor: nil, prev_cursor: nil)
    end

    context "when another organization has a contract with the same external id" do
      let(:other_contract) { create(:contract, organization: create(:organization), external_id: "acme-pro") }

      before { create(:catalog_wallet, organization: other_contract.organization, contract: other_contract, code: "foreign") }

      it "leaves its wallets out" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallets].map { it[:code] }).to eq(["ai_credits"])
      end
    end

    context "when wallets have selectors", :bullet do
      let(:other_contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "support_credits", priority: 20) }

      before do
        product = create(:product, organization:, code: "api_calls")

        [contract_wallet, other_contract_wallet].each do |wallet|
          create(:catalog_wallet_selector, organization:, catalog_wallet: wallet, created_at: 3.minutes.ago)
          create(:catalog_wallet_selector, organization:, catalog_wallet: wallet, selector_type: "product", fee_type: nil, product:,
            created_at: 2.minutes.ago)
          create(:catalog_wallet_selector, organization:, catalog_wallet: wallet, selector_type: "product_filters", fee_type: nil,
            product_filter: create(:product_filter, organization:, product:, code: "premium_#{wallet.code}"), created_at: 1.minute.ago)
        end
      end

      it "renders their scopes without a query per wallet or selector" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallets].to_h { [it[:code], it[:scope]] }).to eq(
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

    context "when the contract does not exist" do
      let(:external_id) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "when the contract has ended" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

      it "returns its wallets" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallets].map { it[:lago_id] }).to eq([contract_wallet.id])
      end
    end

    context "when an ended contract reuses the external id" do
      let(:ended_contract) do
        create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago)
      end

      before { create(:catalog_wallet, organization:, customer:, contract: ended_contract, code: "old_credits") }

      it "asks for the contract code" do
        subject

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}])
      end

      context "with the contract code" do
        subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/wallets", {contract_code: contract.code}) }

        it "returns the wallets of that contract only" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:contract_wallets].map { it[:code] }).to eq(["ai_credits"])
        end
      end

      context "with the code of the ended contract" do
        subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/wallets", {contract_code: ended_contract.code}) }

        it "returns the wallets of the ended contract only" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:contract_wallets].map { [it[:code], it[:contract_code]] }).to eq([["old_credits", ended_contract.code]])
        end
      end
    end

    it_behaves_like "a cursor paginated v2 endpoint", collection: :contract_wallets, model: CatalogWallet do
      let(:paginated_path) { "/api/v2/contracts/#{contract.external_id}/wallets" }
      let(:create_paginated_record) { ->(created_at) { create(:catalog_wallet, organization:, customer:, contract:, created_at:) } }
    end

    it_behaves_like "a v2 list filtered on created_at", collection: :contract_wallets do
      let(:filtered_path) { "/api/v2/contracts/#{contract.external_id}/wallets" }
      let(:create_filtered_record) { ->(created_at) { create(:catalog_wallet, organization:, customer:, contract:, created_at:) } }
    end
  end

  describe "GET /api/v2/contracts/:external_id/wallets/:code" do
    subject { get_with_token(organization, "/api/v2/contracts/#{external_id}/wallets/#{code}", query) }

    let(:external_id) { contract.external_id }
    let(:code) { contract_wallet.code }
    let(:query) { {} }

    include_examples "requires API permission", "contract_wallet", "read"
    include_examples "requires the catalog_wallets flag"

    it "returns the wallet with its balance standing in for the ongoing balance" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:contract_wallet]).to include(
        lago_id: contract_wallet.id, external_contract_id: "acme-pro", external_customer_id: "acme", code: "ai_credits",
        currency: "USD", tax_application: "tax_on_consumption", priority: 10, scope: [],
        balance_cents: 43_000, ongoing_balance_cents: 43_000, credits_balance: "430.00", credits_ongoing_balance: "430.00",
        last_ongoing_balance_sync_at: nil, terminated_at: nil, deleted_at: nil
      )
      expect(json[:contract_wallet].keys).to eq(flat_keys)
    end

    context "when the ongoing balance was synced" do
      let(:last_ongoing_balance_sync_at) { Time.zone.parse("2026-09-30 08:30:00") }

      it "returns the stored ongoing balance" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet]).to include(
          balance_cents: 43_000, ongoing_balance_cents: 41_500, credits_balance: "430.00", credits_ongoing_balance: "415.00",
          last_ongoing_balance_sync_at: "2026-09-30T08:30:00.000000Z"
        )
      end
    end

    context "when the contract is pending" do
      let(:contract) { create(:contract, :pending, organization:, customer:, external_id: "acme-pro") }

      it "returns the wallet" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:lago_id]).to eq(contract_wallet.id)
      end
    end

    context "when the wallet has selectors", :bullet do
      before do
        product = create(:product, organization:, code: "api_calls")
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product", fee_type: nil, product:,
          created_at: 3.minutes.ago)
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product", fee_type: nil,
          product: create(:product, organization:, code: "storage"), with_product_filters: true, created_at: 2.minutes.ago)
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product_filters", fee_type: nil,
          product_filter: create(:product_filter, organization:, product:, code: "premium_model"), created_at: 1.minute.ago)
      end

      it "renders its scope without a query per selector" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:scope]).to eq([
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
        create(:catalog_wallet_applied_tax, organization:, catalog_wallet: contract_wallet, tax:)
        create(:item_metadata, organization:, owner: contract_wallet, value: {"team" => "growth"})
      end

      it "embeds them" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet].keys).to eq(flat_keys + %i[taxes metadata])
        expect(json[:contract_wallet][:taxes].map { it[:code] }).to eq(["vat_20"])
        expect(json[:contract_wallet][:metadata]).to eq(team: "growth")
      end
    end

    context "with the credit_allocations expansion", :bullet do
      let(:query) { {expands: %w[credit_allocations]} }
      let(:product) { create(:product, organization:, code: "api_calls") }
      let(:monthly_allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "monthly_credits",
          billing_cycles: 3, created_at: 2.days.ago)
      end
      let(:storage_allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "storage_credits",
          created_at: 3.days.ago)
      end
      let(:refill_allocation) do
        create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: contract_wallet, code: "top_up",
          created_at: 1.day.ago)
      end
      let(:deleted_allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "old_credits",
          deleted_at: Time.current)
      end
      let(:grant) do
        create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet,
          credit_allocation: monthly_allocation)
      end
      let(:allocations) { [storage_allocation, monthly_allocation, refill_allocation, deleted_allocation, grant] }

      before { allocations }

      it "embeds the kept credit allocations as the credit allocation endpoint lists them, reading the grants once" do
        statements = capture_sql { subject }
        expanded = json[:contract_wallet]

        expect(response).to have_http_status(:success)
        expect(expanded.keys).to eq(flat_keys + [:credit_allocations])
        expect(expanded[:credit_allocations].map { it.slice(:code, :granted_billing_cycles, :remaining_billing_cycles) }).to eq([
          {code: "top_up", granted_billing_cycles: nil, remaining_billing_cycles: nil},
          {code: "monthly_credits", granted_billing_cycles: 1, remaining_billing_cycles: 2},
          {code: "storage_credits", granted_billing_cycles: 0, remaining_billing_cycles: nil}
        ])
        expect(statements.grep(/catalog_wallet_transactions/).size).to eq(1)

        get_with_token(organization, "/api/v2/contracts/#{external_id}/wallets/#{code}/credit_allocations")

        expect(expanded[:credit_allocations]).to eq(json[:credit_allocations])
      end

      context "when the wallet has no credit allocations" do
        let(:allocations) { [] }

        it "embeds an empty list" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:contract_wallet][:credit_allocations]).to eq([])
        end
      end
    end

    context "when it does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when it belongs to another contract" do
      let(:code) { create(:catalog_wallet, organization:, code: "other").code }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when it is deleted" do
      let(:code) { create(:catalog_wallet, organization:, customer:, contract:, code: "old", deleted_at: Time.current).code }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when the contract does not exist" do
      let(:external_id) { "unknown" }

      it "returns a not found error on the wallet" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when the contract has ended" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

      it "returns the wallet" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:lago_id]).to eq(contract_wallet.id)
      end
    end

    context "when an ended contract reuses the external id" do
      let(:ended_contract) do
        create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago)
      end
      let(:query) { {contract_code: contract.code} }

      before { create(:catalog_wallet, organization:, customer:, contract: ended_contract, code: "ai_credits") }

      it "returns the wallet of the contract with that code" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:lago_id]).to eq(contract_wallet.id)
      end
    end

    context "when it belongs to a contract of another organization with the same external id" do
      let(:other_contract) { create(:contract, organization: create(:organization), external_id: "acme-pro") }
      let(:code) { create(:catalog_wallet, organization: other_contract.organization, contract: other_contract, code: "foreign").code }

      before { contract }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end
  end

  describe "POST /api/v2/contracts/:external_id/wallets" do
    subject { post_with_token(organization, "/api/v2/contracts/#{external_id}/wallets#{query_string}", {contract_wallet: create_params}) }

    let(:external_id) { contract.external_id }
    let(:query_string) { "" }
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

    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "refuses an ended contract"

    context "when an ended contract reuses the external id" do
      let(:ended_contract) do
        create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago)
      end

      before { ended_contract }

      it "asks for the contract code and adds nothing" do
        expect { subject }.not_to change(CatalogWallet, :count)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}])
      end

      context "with the contract code" do
        let(:query_string) { "?contract_code=#{contract.code}" }

        it "adds the wallet to that contract" do
          subject

          expect(response).to have_http_status(:success)
          expect(contract.wallets.map(&:code)).to eq(["ai_credits"])
          expect(ended_contract.wallets).to be_empty
        end
      end
    end

    it "adds an empty wallet to the contract" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:contract_wallet]).to include(
        external_contract_id: "acme-pro",
        external_customer_id: "acme",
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
        balance_cents: 0,
        ongoing_balance_cents: 0,
        credits_balance: "0.00",
        credits_ongoing_balance: "0.00",
        last_ongoing_balance_sync_at: nil,
        deleted_at: nil
      )
      expect(json[:contract_wallet].keys).to eq(flat_keys)
      expect(contract.wallets.sole).to have_attributes(id: json[:contract_wallet][:lago_id], taxes: [Tax.find_by(code: "vat_20")])
      expect(contract.wallets.sole.metadata.value).to eq({"team" => "growth"})
    end

    context "when the contract has a plan" do
      let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:, external_id: "acme-pro") }

      it "adds the wallet to the contract and leaves the plan without it" do
        expect { subject }.not_to change(catalog_plan.wallets, :count)

        expect(response).to have_http_status(:success)
        expect(contract.wallets.map(&:code)).to eq(["ai_credits"])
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
        create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.current)
      end

      it "adds the wallet with its credit allocations and renders the wallet alone" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet].keys).to eq(flat_keys)
        expect(contract.wallets.sole.credit_allocations.map { [it.code, it.credit_amount_cents, it.threshold_amount_cents] })
          .to match_array([["monthly_credits", 10_000, nil], ["top_up", 5_000, 0]])
      end

      context "when a credit allocation has an unknown key" do
        before { allow(ContractWallets::CreateService).to receive(:call).and_call_original }

        it "passes each credit allocation to the service without it" do
          subject

          expect(ContractWallets::CreateService).to have_received(:call).with(
            contract:,
            params: hash_including("credit_allocations" => [billing_cycle_params.except(:rate_amount).stringify_keys, ongoing_balance_params.stringify_keys])
          )
        end
      end

      context "when a credit allocation has too many decimals" do
        let(:ongoing_balance_params) { super().merge(credit_amount: "100.005") }

        it "returns a validation error on that credit allocation and adds nothing" do
          expect { subject }.not_to change { [CatalogWallet.count, CatalogWalletCreditAllocation.count] }

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "credit_allocations[1].credit_amount", meta: {}}])
        end
      end

      context "with two ongoing_balance credit allocations" do
        let(:credit_allocations) { [ongoing_balance_params, ongoing_balance_params.merge(code: "second_top_up")] }

        it "returns a validation error on the trigger of the second credit allocation and adds nothing" do
          expect { subject }.not_to change { [CatalogWallet.count, CatalogWalletCreditAllocation.count] }

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_already_exist", field: "credit_allocations[1].trigger", meta: {}}])
        end
      end

      context "with a null list" do
        let(:credit_allocations) { nil }

        it "adds the wallet without credit allocations" do
          expect { subject }.to change(CatalogWallet, :count).by(1)

          expect(response).to have_http_status(:success)
          expect(CatalogWalletCreditAllocation.count).to eq(0)
        end
      end

      context "with a null element" do
        let(:credit_allocations) { [nil] }

        it "adds the wallet without credit allocations" do
          expect { subject }.to change(CatalogWallet, :count).by(1)

          expect(response).to have_http_status(:success)
          expect(CatalogWalletCreditAllocation.count).to eq(0)
        end
      end
    end

    context "with a rate amount" do
      let(:create_params) { super().merge(rate_amount: "1.0") }

      it "ignores it" do
        expect { subject }.to change(CatalogWallet, :count).by(1)

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet].keys).to eq(flat_keys)
      end
    end

    context "when the contract does not exist" do
      let(:external_id) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    context "when the contract belongs to another organization" do
      let(:contract) { create(:contract, organization: create(:organization), external_id: "acme-pro") }

      it "returns a not found error and adds nothing" do
        expect { subject }.not_to change(CatalogWallet, :count)

        expect(response).to be_v2_not_found_error("contract")
      end
    end

    [["a string", "ai_credits"], ["a list", [{code: "ai_credits"}]]].each do |description, root|
      context "when the contract_wallet root is #{description}" do
        let(:create_params) { root }

        it "returns a missing parameter error and adds nothing" do
          expect { subject }.not_to change(CatalogWallet, :count)

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "contract_wallet", meta: {}}])
        end
      end
    end

    context "when a tax does not exist" do
      let(:create_params) { super().merge(tax_codes: ["unknown"]) }

      it "returns a not found error and adds nothing" do
        expect { subject }.not_to change(CatalogWallet, :count)

        expect(response).to be_v2_not_found_error("tax")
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
        expect(json[:contract_wallet][:scope]).to eq(normalized_scope)
      end

      it "renders the same scope on show and index" do
        subject

        get_with_token(organization, "/api/v2/contracts/acme-pro/wallets/ai_credits")
        expect(json[:contract_wallet][:scope]).to eq(normalized_scope)

        get_with_token(organization, "/api/v2/contracts/acme-pro/wallets")
        expect(json[:contract_wallets].sole[:scope]).to eq(normalized_scope)
      end
    end

    context "when the scope is empty" do
      let(:scope_entries) { [] }

      it "leaves the wallet open to every fee" do
        expect { subject }.not_to change(CatalogWalletSelector, :count)

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:scope]).to eq([])
      end
    end

    context "when the scope is left out" do
      let(:create_params) { super().except(:scope) }

      it "leaves the wallet open to every fee" do
        expect { subject }.not_to change(CatalogWalletSelector, :count)

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:scope]).to eq([])
      end
    end

    context "when the scope is null" do
      let(:scope_entries) { nil }

      it "leaves the wallet open to every fee" do
        expect { subject }.not_to change(CatalogWalletSelector, :count)

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:scope]).to eq([])
      end
    end

    describe "validations" do
      [
        ["a priority above 50", {priority: 51}, "value_is_out_of_range", "priority", {max: 50}],
        ["a currency other than the contract's", {currency: "EUR"}, "currency_does_not_match", "currency"],
        ["tax codes that are not a list", {tax_codes: "vat_20"}, "value_is_invalid", "tax_codes"],
        ["metadata that is not an object", {metadata: "growth"}, "value_is_invalid", "metadata"],
        ["an unknown tax application", {tax_application: "tax_free"}, "value_is_invalid", "tax_application", {allowed_values: %w[tax_on_consumption tax_on_purchase]}],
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
            expect { subject }.not_to change { [CatalogWallet.count, CatalogWalletSelector.count, CatalogWalletAppliedTax.count] }

            expect(response).to have_http_status(:unprocessable_content)
            expect(json[:code]).to eq("validation_errors")
            expect(json[:details]).to eq([{code:, field:, meta: meta || {}}])
          end
        end
      end

      context "with a code the contract already uses" do
        before { contract_wallet }

        it "returns a validation error on code" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{code: "value_already_exist", field: "code", meta: {}}])
        end
      end
    end
  end

  describe "PUT /api/v2/contracts/:external_id/wallets/:code" do
    subject do
      put_with_token(organization, "/api/v2/contracts/#{contract.external_id}/wallets/#{code}#{query_string}", {contract_wallet: update_params})
    end

    let(:code) { contract_wallet.code }
    let(:query_string) { "" }
    let(:update_params) { {name: "Credits", priority: 20, scope: [{type: "contract", fee_types: ["fixed"]}]} }

    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "refuses an ended contract"

    context "when an ended contract reuses the external id" do
      let(:ended_contract) do
        create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago)
      end
      let(:ended_wallet) { create(:catalog_wallet, organization:, customer:, contract: ended_contract, code: "ai_credits", priority: 10) }
      let(:query_string) { "?contract_code=#{contract.code}" }

      before { ended_wallet }

      it "updates the wallet of the contract named by its code" do
        subject

        expect(response).to have_http_status(:success)
        expect(contract_wallet.reload.priority).to eq(20)
        expect(ended_wallet.reload.priority).to eq(10)
      end
    end

    it "updates the wallet and keeps its balances" do
      subject

      expect(response).to have_http_status(:success)
      expect(json[:contract_wallet]).to include(
        lago_id: contract_wallet.id, code: "ai_credits", name: "Credits", priority: 20,
        scope: [{type: "contract", fee_types: ["fixed"]}], balance_cents: 43_000, ongoing_balance_cents: 43_000,
        credits_balance: "430.00", credits_ongoing_balance: "430.00"
      )
    end

    context "when the wallet has selectors", :bullet do
      let(:update_params) { {priority: 20} }

      before do
        product = create(:product, organization:, code: "api_calls")
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product_filters", fee_type: nil,
          product_filter: create(:product_filter, organization:, product:, code: "premium_model"), created_at: 3.minutes.ago)
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product", fee_type: nil, product:,
          created_at: 2.minutes.ago)
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product", fee_type: nil,
          product: create(:product, organization:, code: "storage"), created_at: 1.minute.ago)
      end

      it "renders its scope without a query per selector" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:scope]).to eq([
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
      let(:kept_selector) { create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, fee_type: "fixed", created_at: 2.minutes.ago) }
      let(:removed_selector) do
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, selector_type: "product", fee_type: nil, product:, created_at: 1.minute.ago)
      end

      before do
        create(:product_filter, organization:, product:, code: "premium_model")
        kept_selector
        removed_selector
      end

      it "replaces the targets and keeps the unchanged ones" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet][:scope]).to eq([
          {type: "contract", fee_types: ["fixed"]},
          {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
        ])
        expect(contract_wallet.selectors.reload.map(&:selector_type)).to match_array(%w[fee_type product_filters])
        expect(contract_wallet.selectors).to include(kept_selector)
        expect(CatalogWalletSelector.where(id: removed_selector.id)).to be_empty
      end

      context "when the scope is empty" do
        let(:update_params) { {scope: []} }

        it "removes every selector" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:contract_wallet][:scope]).to eq([])
          expect(contract_wallet.selectors.reload).to be_empty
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
            expect(json[:contract_wallet]).to include(priority: 20, scope: [
              {type: "contract", fee_types: ["fixed"]},
              {type: "contract", product_code: "api_calls", with_product_filters: false}
            ])
            expect(contract_wallet.selectors.reload.map(&:id)).to match_array([kept_selector.id, removed_selector.id])
          end
        end
      end

      context "when the scope is not a list" do
        let(:update_params) { {scope: "metered"} }

        it "returns a validation error on scope and keeps the selectors" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{code: "value_is_invalid", field: "scope", meta: {}}])
          expect(contract_wallet.selectors.reload.map(&:id)).to match_array([kept_selector.id, removed_selector.id])
        end
      end
    end

    context "with a null metadata" do
      let(:update_params) { {metadata: nil} }

      before { create(:item_metadata, organization:, owner: contract_wallet, value: {"team" => "growth"}) }

      it "removes the metadata of the wallet" do
        subject

        expect(response).to have_http_status(:success)
        expect(contract_wallet.reload.metadata).to be_nil
      end
    end

    context "with credit allocations" do
      let(:update_params) { {priority: 20, credit_allocations: [{code: "top_up", trigger: "ongoing_balance", credit_amount: "50", priority: 1}]} }
      let(:credit_allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, code: "monthly_credits") }

      before { credit_allocation }

      it "updates the wallet and leaves its credit allocations unchanged" do
        expect { subject }.not_to change { contract_wallet.credit_allocations.reload.map(&:attributes) }

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet]).to include(lago_id: contract_wallet.id, priority: 20)
        expect(contract_wallet.credit_allocations.reload.map(&:code)).to eq(["monthly_credits"])
      end
    end

    [
      ["the currency", {currency: "EUR"}, "currency"],
      ["the tax application", {tax_application: "tax_on_purchase"}, "tax_application"],
      ["the code", {code: "credits"}, "code"]
    ].each do |description, overrides, field|
      context "when #{description} changes" do
        let(:update_params) { {priority: 20}.merge(overrides) }

        it "returns a validation error on #{field} and changes nothing" do
          expect { subject }.not_to change { contract_wallet.reload.attributes }

          expect(response).to have_http_status(:unprocessable_content)
          expect(json[:details]).to eq([{code: "value_cannot_be_changed", field:, meta: {}}])
        end
      end
    end

    context "when the wallet comes from a plan" do
      let(:catalog_plan) { create(:catalog_plan, organization:, currency: "USD") }
      let(:contract) { create(:contract, organization:, customer:, catalog_plan:, external_id: "acme-pro") }
      let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "ai_credits", priority: 10) }

      before { plan_wallet }

      it "updates the contract's wallet and leaves the template unchanged" do
        expect { subject }.not_to change { plan_wallet.reload.attributes }

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet]).to include(priority: 20)
      end
    end

    context "with a rate amount" do
      let(:update_params) { {rate_amount: "1.0", priority: 20} }

      it "ignores it" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet]).to include(lago_id: contract_wallet.id, priority: 20)
        expect(json[:contract_wallet].keys).to eq(flat_keys)
      end
    end

    context "when the contract belongs to another organization" do
      let(:contract) { create(:contract, organization: create(:organization), external_id: "acme-pro") }
      let(:contract_wallet) { create(:catalog_wallet, organization: contract.organization, contract:, code: "ai_credits", priority: 10) }

      it "returns a not found error and changes nothing" do
        expect { subject }.not_to change { contract_wallet.reload.attributes }

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    [["a string", "ai_credits"], ["a list", [{priority: 20}]]].each do |description, root|
      context "when the contract_wallet root is #{description}" do
        let(:update_params) { root }

        it "returns a missing parameter error and changes nothing" do
          expect { subject }.not_to change { contract_wallet.reload.attributes }

          expect(response).to have_http_status(:bad_request)
          expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "contract_wallet", meta: {}}])
        end
      end
    end

    context "when it does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end
  end

  describe "DELETE /api/v2/contracts/:external_id/wallets/:code" do
    subject { delete_with_token(organization, "/api/v2/contracts/#{contract.external_id}/wallets/#{code}#{query_string}") }

    let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits") }
    let(:code) { contract_wallet.code }
    let(:query_string) { "" }

    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "refuses an ended contract"

    context "when an ended contract reuses the external id" do
      let(:ended_contract) do
        create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago)
      end
      let(:ended_wallet) { create(:catalog_wallet, organization:, customer:, contract: ended_contract, code: "ai_credits") }
      let(:query_string) { "?contract_code=#{contract.code}" }

      before { ended_wallet }

      it "deletes the wallet of the contract named by its code" do
        subject

        expect(response).to have_http_status(:success)
        expect(contract_wallet.reload).to be_discarded
        expect(ended_wallet.reload).to be_kept
      end
    end

    it "soft deletes the wallet" do
      freeze_time do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:contract_wallet]).to include(
          lago_id: contract_wallet.id,
          balance_cents: 0,
          ongoing_balance_cents: 0,
          credits_balance: "0.00",
          credits_ongoing_balance: "0.00",
          deleted_at: Time.current.iso8601(6)
        )
        expect(contract.wallets).to be_empty
      end
    end

    context "when usage has spent past the balance" do
      let(:contract_wallet) do
        create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", ongoing_balance_cents: -1_250,
          last_ongoing_balance_sync_at: Time.zone.parse("2026-09-30 08:30:00"))
      end

      it "soft deletes the wallet" do
        freeze_time do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:contract_wallet]).to include(
            lago_id: contract_wallet.id,
            balance_cents: 0,
            ongoing_balance_cents: -1_250,
            credits_balance: "0.00",
            credits_ongoing_balance: "-12.50",
            deleted_at: Time.current.iso8601(6)
          )
          expect(contract.wallets).to be_empty
        end
      end
    end

    context "when the wallet holds credit" do
      let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits", balance_cents: 43_000) }

      it "returns a forbidden error and keeps the wallet" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "wallet_holds_credit", details: [])
        expect(contract_wallet.reload).to be_kept
      end
    end

    context "when the wallet has a credit allocation" do
      before { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet) }

      it "returns a forbidden error and keeps the wallet" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "wallet_has_credit_allocations", details: [])
        expect(contract_wallet.reload).to be_kept
      end
    end

    context "when the contract belongs to another organization" do
      let(:contract) { create(:contract, organization: create(:organization), external_id: "acme-pro") }
      let(:contract_wallet) { create(:catalog_wallet, organization: contract.organization, contract:, code: "ai_credits") }

      it "returns a not found error and keeps the wallet" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
        expect(contract_wallet.reload).to be_kept
      end
    end

    context "when it does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end
  end
end
