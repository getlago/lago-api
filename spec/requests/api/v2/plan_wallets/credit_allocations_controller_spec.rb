# frozen_string_literal: true

require "rails_helper"

describe Api::V2::PlanWallets::CreditAllocationsController do
  let(:organization) { create(:organization, feature_flags:) }
  let(:feature_flags) { %w[product_catalog catalog_wallets] }
  let(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }
  let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "prepaid", currency: "USD") }
  let(:product) { create(:product, organization:, code: "api_calls") }
  let(:allocation) do
    create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_credits", priority: 10)
  end
  let(:plan_code) { catalog_plan.code }
  let(:wallet_code) { plan_wallet.code }
  let(:path) { "/api/v2/plans/#{plan_code}/wallets/#{wallet_code}/credit_allocations" }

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

  shared_examples "requires the plan wallet" do
    context "when the plan does not exist" do
      let(:plan_code) { "unknown" }

      it "returns a not found error on the plan wallet" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end

    context "when the plan belongs to another organization" do
      let(:other_organization) { create(:organization, feature_flags:) }
      let(:other_plan) { create(:catalog_plan, organization: other_organization, code: "shared_plan", currency: "USD") }
      let(:plan_code) { "shared_plan" }
      let(:wallet_code) { "shared" }

      before do
        other_wallet = create(:plan_wallet, organization: other_organization, catalog_plan: other_plan, code: "shared")
        create(:plan_wallet_credit_allocation, organization: other_organization, plan_wallet: other_wallet, code: "monthly_credits")
      end

      it "returns a not found error on the plan wallet" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end

    context "when the wallet does not exist" do
      let(:wallet_code) { "unknown" }

      it "returns a not found error on the wallet" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end

    context "when the wallet was removed from the plan" do
      let(:wallet_code) { create(:plan_wallet, organization:, catalog_plan:, code: "old", deleted_at: Time.current).code }

      it "returns a not found error on the wallet" do
        subject

        expect(response).to be_v2_not_found_error("plan_wallet")
      end
    end
  end

  def allocation_json(credit_allocation, **attributes)
    {
      lago_id: credit_allocation.id,
      lago_wallet_id: plan_wallet.id,
      wallet_code: "prepaid",
      currency: "USD",
      plan_code: "pro",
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
      created_at: credit_allocation.created_at.iso8601(6),
      updated_at: credit_allocation.updated_at.iso8601(6),
      deleted_at: nil,
      **attributes
    }
  end

  describe "GET /api/v2/plans/:plan_code/wallets/:wallet_code/credit_allocations" do
    subject { get_with_token(organization, path, query) }

    let(:query) { {} }

    include_examples "requires API permission", "plan_wallet", "read"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the plan wallet"

    context "when the wallet has credit allocations" do
      before do
        create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_credits", created_at: 2.minutes.ago)
        create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "top_up", created_at: 1.minute.ago)
        create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "removed", deleted_at: Time.current)
        other_wallet = create(:plan_wallet, organization:, catalog_plan:, code: "other")
        create(:plan_wallet_credit_allocation, organization:, plan_wallet: other_wallet, product:, code: "other_rule")
      end

      it "returns the kept credit allocations of the wallet, newest first and unpaginated" do
        subject

        expect(response).to have_http_status(:success)
        expect(json.keys).to eq([:credit_allocations])
        expect(json[:credit_allocations].map { it[:code] }).to eq(%w[top_up monthly_credits])
      end
    end

    %w[applied_rate_cards entitlements].each do |other_resource|
      context "when the wallet is coded #{other_resource}" do
        let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: other_resource, currency: "USD") }

        before { allocation }

        it "returns the credit allocations of the wallet" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:credit_allocations].sole).to include(code: "monthly_credits", wallet_code: other_resource)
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

    context "with pagination parameters" do
      let(:query) { {page: 2} }

      it "returns a bad request error" do
        subject

        expect(response).to have_http_status(:bad_request)
        expect(json).to eq(code: "invalid_pagination_parameter", details: [{code: "not_paginated", field: "page", meta: {}}])
      end
    end
  end

  describe "GET /api/v2/plans/:plan_code/wallets/:wallet_code/credit_allocations/:code" do
    subject { get_with_token(organization, "#{path}/#{code}") }

    let(:code) { allocation.code }

    include_examples "requires API permission", "plan_wallet", "read"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the plan wallet"

    it "returns the credit allocation in the plan shape" do
      subject

      expect(response).to have_http_status(:success)
      expect(json).to eq(credit_allocation: allocation_json(allocation))
    end

    %w[alerts credit_allocations monthly.credits].each do |allocation_code|
      context "when its code is #{allocation_code}" do
        let(:allocation) { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: allocation_code) }

        it "returns the credit allocation" do
          subject

          expect(response).to have_http_status(:success)
          expect(json[:credit_allocation][:code]).to eq(allocation_code)
        end
      end
    end

    context "when the credit allocation was deleted" do
      let(:allocation) { create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "removed", deleted_at: Time.current) }

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end

    context "when its code is the one of another wallet's credit allocation" do
      let(:code) { "other_rule" }

      before do
        other_wallet = create(:plan_wallet, organization:, catalog_plan:, code: "other")
        create(:plan_wallet_credit_allocation, organization:, plan_wallet: other_wallet, product:, code: "other_rule")
      end

      it "returns a not found error" do
        subject

        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end
  end

  describe "POST /api/v2/plans/:plan_code/wallets/:wallet_code/credit_allocations" do
    subject { post_with_token(organization, path, {credit_allocation: create_params}) }

    let(:create_params) do
      {code: "monthly_credits", trigger: "billing_cycle", product_code: "api_calls", credit_amount: "100", priority: 10, billing_cycles: nil}
    end

    before do
      rate_card = create(:rate_card, organization:, product:)
      create(:rate_card_rate, organization:, rate_card:)
      create(:plan_rate_card, organization:, catalog_plan:, rate_card:)
    end

    include_examples "requires API permission", "plan_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the plan wallet"

    it "creates the billing_cycle credit allocation and enqueues nothing" do
      expect { subject }.not_to have_enqueued_job

      expect(response).to have_http_status(:ok)
      created = plan_wallet.credit_allocations.sole
      expect(created).to have_attributes(code: "monthly_credits", product:, credit_amount_cents: 10_000, priority: 10, billing_cycles: nil)
      expect(json).to eq(credit_allocation: allocation_json(created))
    end

    context "with an ongoing_balance credit allocation" do
      let(:create_params) do
        {
          code: "top_up",
          trigger: "ongoing_balance",
          credit_amount: "100",
          threshold_credits: "0",
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          priority: 10
        }
      end

      it "creates it and returns the plan shape" do
        expect { subject }.not_to have_enqueued_job

        expect(response).to have_http_status(:ok)
        created = plan_wallet.credit_allocations.sole
        expect(created).to have_attributes(trigger: "ongoing_balance", credit_amount_cents: 10_000, threshold_amount_cents: 0)
        expect(json).to eq(credit_allocation: allocation_json(
          created,
          code: "top_up",
          trigger: "ongoing_balance",
          product_code: nil,
          threshold_credits: "0.00",
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false
        ))
      end
    end

    shared_examples "refuses the credit allocation" do |code, field|
      it "returns a validation error on #{field} and creates nothing" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code:, field:, meta: {}}])
        expect(PlanWalletCreditAllocation.where(plan_wallet_id: plan_wallet.id)).to be_empty
      end
    end

    context "with an amount finer than the currency" do
      let(:create_params) { super().merge(credit_amount: "100.005") }

      include_examples "refuses the credit allocation", "value_is_invalid", "credit_amount"
    end

    context "with a product not priced on the plan" do
      let(:create_params) { super().merge(product_code: create(:product, organization:, code: "storage").code) }

      include_examples "refuses the credit allocation", "product_not_priced", "product_code"
    end

    context "with the code of a kept credit allocation" do
      before { allocation }

      it "returns a validation error on code and creates nothing" do
        subject

        expect(response).to have_http_status(:unprocessable_content)
        expect(json).to eq(code: "validation_errors", details: [{code: "value_already_exist", field: "code", meta: {}}])
        expect(plan_wallet.credit_allocations.sole).to eq(allocation)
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
        expect(json).to eq(code: "missing_parameter", details: [{code: "missing", field: "credit_allocation", meta: {}}])
      end
    end
  end

  describe "PUT /api/v2/plans/:plan_code/wallets/:wallet_code/credit_allocations/:code" do
    subject { put_with_token(organization, "#{path}/#{code}", {credit_allocation: update_params}) }

    let(:code) { allocation.code }
    let(:update_params) { {credit_amount: "250.50", priority: 5, billing_cycles: 2} }

    include_examples "requires API permission", "plan_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the plan wallet"

    it "edits the credit allocation in place" do
      allocation_id = allocation.id

      subject

      expect(response).to have_http_status(:ok)
      expect(json).to eq(credit_allocation: allocation_json(allocation.reload, credit_amount: "250.50", priority: 5, billing_cycles: 2))
      expect(allocation).to have_attributes(id: allocation_id, credit_amount_cents: 25_050, priority: 5, billing_cycles: 2)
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

    context "with a new code" do
      let(:update_params) { {code: "renamed_credits"} }

      it "renames the credit allocation" do
        subject

        expect(response).to have_http_status(:ok)
        expect(json).to eq(credit_allocation: allocation_json(allocation.reload, code: "renamed_credits"))
        expect(allocation.code).to eq("renamed_credits")
      end

      context "when another credit allocation of the wallet has it" do
        before { create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "renamed_credits") }

        it "returns a validation error on code and keeps the code" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "value_already_exist", field: "code", meta: {}}])
          expect(allocation.reload.code).to eq("monthly_credits")
        end
      end

      context "when the plan has a contract" do
        before { create(:contract, organization:, customer: create(:customer, organization:), catalog_plan:) }

        it "returns a plan_locked error and keeps the code" do
          subject

          expect(response).to have_http_status(:unprocessable_content)
          expect(json).to eq(code: "validation_errors", details: [{code: "plan_locked", field: "code", meta: {}}])
          expect(allocation.reload.code).to eq("monthly_credits")
        end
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

  describe "DELETE /api/v2/plans/:plan_code/wallets/:wallet_code/credit_allocations/:code" do
    subject { delete_with_token(organization, "#{path}/#{code}") }

    let(:code) { allocation.code }

    include_examples "requires API permission", "plan_wallet", "write"
    include_examples "requires the catalog_wallets flag"
    include_examples "requires the plan wallet"

    it "soft-deletes the credit allocation, which then answers not found" do
      freeze_time do
        subject

        expect(response).to have_http_status(:ok)
        expect(json).to eq(credit_allocation: allocation_json(allocation.reload, updated_at: Time.current.iso8601(6), deleted_at: Time.current.iso8601(6)))
        expect(allocation).to be_discarded

        get_with_token(organization, "#{path}/#{code}")
        expect(response).to be_v2_not_found_error("credit_allocation")
      end
    end

    context "when another request deletes it first" do
      before do
        allow(CatalogWalletCreditAllocations::DestroyService).to receive(:call).and_wrap_original do |original, **args|
          PlanWalletCreditAllocation.find(allocation.id).discard!
          original.call(**args)
        end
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
