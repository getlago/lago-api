# frozen_string_literal: true

require "rails_helper"

describe Api::V2::ContractWallets::CreditAllocationsController do
  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:customer) { create(:customer, organization:, external_id: "acme", currency: "USD") }
  let(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro") }
  let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD") }
  let(:product) { create(:product, organization:, code: "api_calls") }
  let(:allocation) do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "monthly_credits", priority: 10)
  end
  let(:external_id) { contract.external_id }
  let(:wallet_code) { contract_wallet.code }
  let(:path) { "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}/credit_allocations" }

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

  shared_examples "requires the contract wallet" do
    context "when the wallet does not exist" do
      let(:wallet_code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when the wallet was removed from the contract" do
      let(:wallet_code) { create(:catalog_wallet, organization:, customer:, contract:, code: "old", deleted_at: Time.current).code }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end

    context "when the wallet belongs to a contract of another organization with the same external id" do
      let(:other_organization) { create(:organization, feature_flags:) }
      let(:other_contract) { create(:contract, organization: other_organization, external_id: "shared") }
      let(:external_id) { "shared" }
      let(:wallet_code) { "shared_wallet" }

      before do
        other_wallet = create(:catalog_wallet, organization: other_organization, contract: other_contract, code: "shared_wallet")
        create(:catalog_wallet_credit_allocation, organization: other_organization, catalog_wallet: other_wallet, code: "monthly_credits")
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("contract_wallet")
      end
    end
  end

  def allocation_json(credit_allocation, **attributes)
    {
      lago_id: credit_allocation.id,
      lago_wallet_id: contract_wallet.id,
      wallet_code: "prepaid",
      currency: "USD",
      lago_contract_id: contract.id,
      external_contract_id: "acme-pro",
      contract_code: contract.code,
      external_customer_id: "acme",
      code: credit_allocation.code,
      trigger: "billing_cycle",
      product_code: "api_calls",
      product_filter_code: nil,
      credit_amount: "100.00",
      threshold_credits: nil,
      purchase_amount_cents: nil,
      invoice_requires_successful_payment: nil,
      billing_cycles: nil,
      priority: 10,
      granted_billing_cycles: 0,
      remaining_billing_cycles: nil,
      created_at: credit_allocation.created_at.iso8601(6),
      updated_at: credit_allocation.updated_at.iso8601(6),
      deleted_at: nil,
      **attributes
    }
  end

  def create_grant(credit_allocation, *traits, **attributes)
    create(:catalog_wallet_transaction, :billing_cycle_grant, *traits, organization:, catalog_wallet: contract_wallet, credit_allocation:, **attributes)
  end

  describe "GET /api/v2/contracts/:external_id/wallets/:wallet_code/credit_allocations" do
    subject { get_with_token(organization, path, query) }

    let(:query) { {} }

    include_examples "requires API permission", "contract_wallet", "read"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    context "when the wallet has credit allocations" do
      let(:allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "monthly_credits",
          billing_cycles: 3, created_at: 2.minutes.ago)
      end
      let(:ongoing_allocation) do
        create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: contract_wallet, code: "top_up",
          created_at: 1.minute.ago)
      end

      before do
        allocation
        ongoing_allocation
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "removed", deleted_at: Time.current)
        other_wallet = create(:catalog_wallet, organization:, customer:, contract:, code: "other")
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: other_wallet, product:, code: "other_rule")
      end

      it "returns the kept credit allocations of the wallet, newest first and unpaginated" do
        subject

        expect(response).to have_http_status(:success)
        expect(json.keys).to eq([:credit_allocations])
        expect(json[:credit_allocations].map { it[:code] }).to eq(%w[top_up monthly_credits])
      end

      context "when a credit allocation has grants" do
        before do
          create_grant(allocation)
          create_grant(allocation, :failed, source_cycle_started_at: 1.month.ago.beginning_of_month)
        end

        it "renders the granted and remaining billing cycles, without a failed grant" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:credit_allocations].map { it.slice(:code, :granted_billing_cycles, :remaining_billing_cycles) }).to eq([
            {code: "top_up", granted_billing_cycles: nil, remaining_billing_cycles: nil},
            {code: "monthly_credits", granted_billing_cycles: 1, remaining_billing_cycles: 2}
          ])
        end
      end

      context "when the credit allocations have sources" do
        let(:product_filter) { create(:product_filter, organization:, product:, code: "gpu") }
        let(:filter_allocation) do
          create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product: nil, product_filter:,
            code: "gpu_credits")
        end

        context "with grants", :bullet do
          before do
            create_grant(allocation)
            create_grant(filter_allocation)
          end

          it "renders them without a query per credit allocation" do
            subject

            expect(response).to have_http_status(:success)
            expect(json[:credit_allocations].map { it.slice(:code, :product_code, :product_filter_code, :granted_billing_cycles) }).to eq([
              {code: "gpu_credits", product_code: "api_calls", product_filter_code: "gpu", granted_billing_cycles: 1},
              {code: "top_up", product_code: nil, product_filter_code: nil, granted_billing_cycles: nil},
              {code: "monthly_credits", product_code: "api_calls", product_filter_code: nil, granted_billing_cycles: 1}
            ])
          end
        end
      end

      context "when the wallet has ended" do
        let(:contract_wallet) do
          create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
        end

        it "still returns its credit allocations" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:credit_allocations].map { it[:code] }).to eq(%w[top_up monthly_credits])
        end
      end

      context "when the contract has ended" do
        let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

        it "still returns the credit allocations" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:credit_allocations].map { it[:code] }).to eq(%w[top_up monthly_credits])
        end
      end

      context "when an ended contract reuses the external id" do
        let(:ended_contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro", started_at: 2.months.ago) }

        before { create(:catalog_wallet, organization:, customer:, contract: ended_contract, code: "prepaid") }

        it "asks for the contract code" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "contract_code", meta: {}}])
        end

        context "with the contract code" do
          let(:query) { {contract_code: contract.code} }

          it "returns the credit allocations of that contract's wallet" do
            subject

            expect(response).to have_http_status(:success)
            expect(json[:credit_allocations].map { it[:code] }).to eq(%w[top_up monthly_credits])
          end
        end
      end
    end

    context "when the wallet has no credit allocation" do
      it "returns an empty list" do
        subject

        expect(response).to have_http_status(:success)
        expect(json).to eq(credit_allocations: [])
      end
    end

    describe "grant counts" do
      shared_examples "counts the grants of every credit allocation in one query" do
        before do
          create_list(:catalog_wallet_credit_allocation, allocations_count, organization:, catalog_wallet: contract_wallet, product:).each do
            create_grant(it)
          end
        end

        it "reads the grants once" do
          statements = capture_sql { subject }

          expect(response).to have_http_status(:success)
          expect(json[:credit_allocations].map { it[:granted_billing_cycles] }).to eq([1] * allocations_count)
          expect(statements.grep(/catalog_wallet_transactions/).size).to eq(1)
        end
      end

      context "with one credit allocation" do
        let(:allocations_count) { 1 }

        include_examples "counts the grants of every credit allocation in one query"
      end

      context "with three credit allocations" do
        let(:allocations_count) { 3 }

        include_examples "counts the grants of every credit allocation in one query"
      end
    end

    context "with pagination parameters" do
      let(:query) { {page: 2} }

      it "returns a bad request error" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: "page", meta: {}}])
      end
    end

    context "when the external id contains a dot" do
      let(:contract) { create(:contract, organization:, customer:, external_id: "acme.pro") }

      context "with a wallet code that contains a dot" do
        let(:contract_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "pre.paid", currency: "USD") }

        before { allocation }

        it "returns the wallet's credit allocations" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:credit_allocations].map { it[:code] }).to eq(%w[monthly_credits])
        end
      end
    end
  end

  describe "GET /api/v2/contracts/:external_id/wallets/:wallet_code/credit_allocations/:code" do
    subject { get_with_token(organization, "#{path}/#{code}") }

    let(:code) { allocation.code }

    include_examples "requires API permission", "contract_wallet", "read"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    it "returns the credit allocation" do
      subject

      expect(response).to have_http_status(:success)
      expect(json).to eq(credit_allocation: allocation_json(allocation))
    end

    context "when the credit allocation has grants" do
      let(:allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "monthly_credits",
          priority: 10, billing_cycles: 3)
      end

      before do
        create_grant(allocation)
        create_grant(allocation, :failed, source_cycle_started_at: 1.month.ago.beginning_of_month)
      end

      it "returns the granted and remaining billing cycles" do
        subject

        expect(response).to have_http_status(:success)
        expect(json).to eq(credit_allocation: allocation_json(allocation, billing_cycles: 3, granted_billing_cycles: 1, remaining_billing_cycles: 2))
      end
    end

    context "with an ongoing_balance credit allocation" do
      let(:allocation) do
        create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: contract_wallet, code: "top_up", priority: 10)
      end

      it "returns its threshold as a decimal string and no counts" do
        subject

        expect(response).to have_http_status(:success)
        expect(json).to eq(credit_allocation: allocation_json(
          allocation,
          trigger: "ongoing_balance",
          product_code: nil,
          threshold_credits: "20.00",
          purchase_amount_cents: 8_000,
          invoice_requires_successful_payment: true,
          granted_billing_cycles: nil
        ))
      end
    end

    %w[alerts transactions credit_allocations monthly.credits].each do |allocation_code|
      context "when its code is #{allocation_code}" do
        let(:allocation) { create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: allocation_code) }

        it "returns the credit allocation" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:credit_allocation][:code]).to eq(allocation_code)
        end
      end
    end

    context "when the credit allocation was deleted" do
      let(:allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "removed", deleted_at: Time.current)
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end

    context "when its code is the one of another wallet's credit allocation" do
      let(:code) { "other_rule" }

      before do
        other_wallet = create(:catalog_wallet, organization:, customer:, contract:, code: "other")
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: other_wallet, product:, code: "other_rule")
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end

    context "when the wallet has ended" do
      let(:contract_wallet) do
        create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
      end

      it "still returns the credit allocation" do
        subject

        expect(response).to have_http_status(:success)
        expect(json[:credit_allocation][:code]).to eq("monthly_credits")
      end
    end
  end

  describe "POST /api/v2/contracts/:external_id/wallets/:wallet_code/credit_allocations" do
    subject { post_with_token(organization, path, {credit_allocation: create_params}) }

    let(:rate_card) { create(:rate_card, organization:, product:) }
    let(:create_params) do
      {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", credit_amount: "100", priority: 10, billing_cycles: nil}
    end

    before do
      create(:rate_card_rate, organization:, rate_card:)
      create(:contract_rate_card, organization:, contract:, rate_card:, effective_date: Date.current)
    end

    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    it "creates the billing_cycle credit allocation and enqueues nothing" do
      expect { subject }.not_to have_enqueued_job

      expect(response).to have_http_status(:ok)
      created = contract_wallet.credit_allocations.sole
      expect(created).to have_attributes(code: "monthly_credits", product:, credit_amount_cents: 10_000, priority: 10, billing_cycles: nil)
      expect(json).to eq(credit_allocation: allocation_json(created))
    end

    context "with a product filter credit allocation" do
      let(:product_filter) { create(:product_filter, organization:, product:, code: "premium_model") }
      let(:rate_card) { create(:rate_card, organization:, product:, product_filter:) }
      let(:create_params) { super().merge(product_filter_code: "premium_model") }

      it "creates it on the filter only" do
        subject

        expect(response).to have_http_status(:ok)
        created = contract_wallet.credit_allocations.sole
        expect(created).to have_attributes(product_id: nil, product_filter_id: product_filter.id)
        expect(json).to eq(credit_allocation: allocation_json(created, product_filter_code: "premium_model"))
      end
    end

    context "with an ongoing_balance credit allocation" do
      let(:create_params) do
        {
          code: "top_up",
          trigger: "ongoing_balance",
          product_code: nil,
          product_filter_code: nil,
          billing_cycles: nil,
          credit_amount: "50",
          threshold_credits: "0",
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          priority: 10,
          expiration: {unit: "month", value: 3}
        }
      end

      it "creates it without the expiration and enqueues nothing" do
        expect { subject }.not_to have_enqueued_job

        expect(response).to have_http_status(:ok)
        created = contract_wallet.credit_allocations.sole
        expect(created).to have_attributes(trigger: "ongoing_balance", credit_amount_cents: 5_000, threshold_amount_cents: 0, purchase_amount_cents: 0)
        expect(json).to eq(credit_allocation: allocation_json(
          created,
          code: "top_up",
          trigger: "ongoing_balance",
          product_code: nil,
          credit_amount: "50.00",
          threshold_credits: "0.00",
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          granted_billing_cycles: nil
        ))
      end
    end

    shared_examples "refuses the credit allocation" do |code, field|
      it "returns a validation error on #{field} and creates nothing" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code:, field:, meta: {}}])
        expect(CatalogWalletCreditAllocation.where(catalog_wallet_id: contract_wallet.id, code: "monthly_credits").count).to eq(expected_kept)
      end
    end

    context "without a required field" do
      let(:create_params) { super().except(:priority) }
      let(:expected_kept) { 0 }

      include_examples "refuses the credit allocation", "value_is_mandatory", "priority"
    end

    context "with a field of the other trigger" do
      let(:create_params) { super().merge(threshold_credits: "10") }
      let(:expected_kept) { 0 }

      include_examples "refuses the credit allocation", "not_supported", "threshold_credits"
    end

    context "with an amount finer than the currency" do
      let(:create_params) { super().merge(credit_amount: "100.005") }
      let(:expected_kept) { 0 }

      include_examples "refuses the credit allocation", "value_is_invalid", "credit_amount"
    end

    context "with an amount sent as a number" do
      let(:create_params) { super().merge(credit_amount: 100) }
      let(:expected_kept) { 0 }

      include_examples "refuses the credit allocation", "value_is_invalid", "credit_amount"
    end

    context "with an unknown trigger" do
      let(:create_params) { super().merge(trigger: "weekly") }

      it "returns a validation error listing the allowed triggers and creates nothing" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(
          code: "validation_errors",
          details: [{code: "value_is_invalid", field: "trigger", meta: {allowed_values: %w[billing_cycle ongoing_balance]}}]
        )
        expect(contract_wallet.credit_allocations).to be_empty
      end
    end

    context "with a product not priced on the contract" do
      let(:create_params) { super().merge(product_code: create(:product, organization:, code: "storage").code) }
      let(:expected_kept) { 0 }

      include_examples "refuses the credit allocation", "product_not_priced", "product_code"
    end

    context "with the code of a kept credit allocation" do
      let(:expected_kept) { 1 }

      before { allocation }

      include_examples "refuses the credit allocation", "value_already_exist", "code"
    end

    context "with a code above 255 characters" do
      let(:create_params) { super().merge(code: "a" * 256) }

      it "returns a validation error on code and creates nothing" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_too_long", field: "code", meta: {max_length: 255}}])
        expect(contract_wallet.credit_allocations).to be_empty
      end
    end

    context "when the credit_allocation parameter is a string" do
      subject { post_with_token(organization, path, {credit_allocation: "monthly_credits"}) }

      it "returns a bad request error" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "credit_allocation", meta: {}}])
      end
    end

    context "when the credit_allocation parameter is a list" do
      subject { post_with_token(organization, path, {credit_allocation: [create_params]}) }

      it "returns a bad request error" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "credit_allocation", meta: {}}])
      end
    end

    context "without the credit_allocation parameter" do
      subject { post_with_token(organization, path, {}) }

      it "returns a bad request error" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("missing_parameter")
      end
    end

    context "when the wallet has ended" do
      let(:contract_wallet) do
        create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
      end

      it "returns a forbidden error and creates nothing" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "wallet_terminated", details: [])
        expect(contract_wallet.credit_allocations).to be_empty
      end
    end

    context "when the contract has ended" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

      it "returns a forbidden error and creates nothing" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "contract_not_live", details: [])
        expect(contract_wallet.credit_allocations).to be_empty
      end
    end

    context "when the contract was canceled" do
      let(:contract) { create(:contract, :canceled, organization:, customer:, external_id: "acme-pro") }

      it "returns a forbidden error and creates nothing" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "contract_not_live", details: [])
        expect(contract_wallet.credit_allocations).to be_empty
      end
    end
  end

  describe "PUT /api/v2/contracts/:external_id/wallets/:wallet_code/credit_allocations/:code" do
    subject { put_with_token(organization, "#{path}/#{code}", {credit_allocation: update_params}) }

    let(:code) { allocation.code }
    let(:update_params) { {credit_amount: "250.50", priority: 5, billing_cycles: 2, expiration: {unit: "month", value: 3}} }

    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    it "edits the credit allocation in place" do
      subject

      expect(response).to have_http_status(:ok)
      expect(json).to eq(credit_allocation: allocation_json(
        allocation.reload, credit_amount: "250.50", priority: 5, billing_cycles: 2, remaining_billing_cycles: 2
      ))
      expect(allocation).to have_attributes(credit_amount_cents: 25_050, priority: 5, billing_cycles: 2)
    end

    context "with the same identity values" do
      let(:update_params) { {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", product_filter_code: nil, priority: 5} }

      it "accepts them" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json[:credit_allocation]).to include(lago_id: allocation.id, priority: 5)
      end
    end

    context "with an ongoing_balance credit allocation" do
      let(:allocation) do
        create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: contract_wallet, code: "top_up", priority: 10)
      end
      let(:update_params) { {threshold_credits: "0.5", credit_amount: "75", purchase_amount_cents: 0, invoice_requires_successful_payment: false} }

      it "edits its threshold and purchase price in place" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json).to eq(credit_allocation: allocation_json(
          allocation.reload,
          trigger: "ongoing_balance",
          product_code: nil,
          credit_amount: "75.00",
          threshold_credits: "0.50",
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          granted_billing_cycles: nil
        ))
        expect(allocation).to have_attributes(credit_amount_cents: 7_500, threshold_amount_cents: 50, purchase_amount_cents: 0)
      end
    end

    context "with an amount sent as a number" do
      let(:update_params) { {credit_amount: 100} }

      it "returns a validation error and changes nothing" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_invalid", field: "credit_amount", meta: {}}])
        expect(allocation.reload.credit_amount_cents).to eq(10_000)
      end
    end

    context "with another trigger" do
      let(:update_params) { {trigger: "ongoing_balance"} }

      it "returns a validation error and changes nothing" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_cannot_be_changed", field: "trigger", meta: {}}])
        expect(allocation.reload.trigger).to eq("billing_cycle")
      end
    end

    context "with an explicit null on a required field" do
      let(:update_params) { {credit_amount: nil} }

      it "returns a validation error and changes nothing" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_is_mandatory", field: "credit_amount", meta: {}}])
        expect(allocation.reload.credit_amount_cents).to eq(10_000)
      end
    end

    context "when the wallet has ended" do
      let(:contract_wallet) do
        create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
      end

      it "returns a forbidden error and changes nothing" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "wallet_terminated", details: [])
        expect(allocation.reload.credit_amount_cents).to eq(10_000)
      end
    end

    context "when the contract has ended" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

      it "returns a forbidden error and changes nothing" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "contract_not_live", details: [])
        expect(allocation.reload.credit_amount_cents).to eq(10_000)
      end
    end

    context "when the credit allocation was deleted" do
      let(:allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "removed", deleted_at: Time.current)
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end

    context "when it does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end

    context "without the credit_allocation parameter" do
      subject { put_with_token(organization, "#{path}/#{code}", {}) }

      it "returns a bad request error" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json[:code]).to eq("missing_parameter")
      end
    end
  end

  describe "DELETE /api/v2/contracts/:external_id/wallets/:wallet_code/credit_allocations/:code" do
    subject { delete_with_token(organization, "#{path}/#{code}") }

    let(:code) { allocation.code }

    include_examples "requires API permission", "contract_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the contract wallet"

    it "soft-deletes the credit allocation, which then no longer blocks the wallet's deletion" do
      freeze_time do
        subject

        expect(response).to have_http_status(:ok)
        expect(json).to eq(credit_allocation: allocation_json(allocation.reload, updated_at: Time.current.iso8601(6), deleted_at: Time.current.iso8601(6)))
        expect(allocation).to be_discarded

        get_with_token(organization, "#{path}/#{code}")
        expect(response).to be_v2_not_found_error("credit_allocation")

        delete_with_token(organization, "/api/v2/contracts/#{external_id}/wallets/#{wallet_code}")
        expect(response).to have_http_status(:ok)
        expect(contract_wallet.reload).to be_discarded
      end
    end

    context "when the credit allocation has grants" do
      let(:grant) { create_grant(allocation) }

      before { grant }

      it "keeps them linked to the credit allocation" do
        subject

        expect(response).to have_http_status(:ok)
        expect(grant.reload.credit_allocation_id).to eq(allocation.id)
      end
    end

    context "when the wallet has ended" do
      let(:contract_wallet) do
        create(:catalog_wallet, organization:, customer:, contract:, code: "prepaid", currency: "USD", terminated_at: Time.current)
      end

      it "returns a forbidden error and deletes nothing" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "wallet_terminated", details: [])
        expect(allocation.reload).to be_kept
      end
    end

    context "when the contract has ended" do
      let(:contract) { create(:contract, :terminated, organization:, customer:, external_id: "acme-pro") }

      it "returns a forbidden error and deletes nothing" do
        subject

        expect(response).to have_http_status(:forbidden)
        expect(json).to eq(code: "contract_not_live", details: [])
        expect(allocation.reload).to be_kept
      end
    end

    context "when the credit allocation was deleted" do
      let(:allocation) do
        create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "removed", deleted_at: Time.current)
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end

    context "when it does not exist" do
      let(:code) { "unknown" }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end
  end
end
