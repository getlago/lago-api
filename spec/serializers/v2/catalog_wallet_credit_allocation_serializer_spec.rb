# frozen_string_literal: true

require "rails_helper"

describe V2::CatalogWalletCreditAllocationSerializer do
  subject(:payload) { described_class.new(loaded_allocation).serialize }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:product) { create(:product, organization:, code: "gpu") }

  let(:currency) { "USD" }
  let(:customer) { create(:customer, organization:, external_id: "cus_42", currency:) }
  let(:contract) { create(:contract, organization:, customer:, external_id: "ctr_42", code: "enterprise") }
  let(:catalog_wallet) { create(:catalog_wallet, organization:, customer:, contract:, code: "ai_credits") }
  let(:billing_cycles) { 3 }
  let(:allocation) do
    create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, code: "monthly_gpu",
      credit_amount_cents: 10_000, priority: 10, billing_cycles:)
  end
  let(:loaded_allocation) { CatalogWalletCreditAllocation.preload(described_class::PRELOADS).find(allocation.id) }
  let(:billing_cycle_payload) do
    {
      lago_id: allocation.id,
      lago_wallet_id: catalog_wallet.id,
      wallet_code: "ai_credits",
      currency: "USD",
      lago_contract_id: contract.id,
      external_contract_id: "ctr_42",
      contract_code: "enterprise",
      external_customer_id: "cus_42",
      code: "monthly_gpu",
      trigger: "billing_cycle",
      product_code: "gpu",
      product_filter_code: nil,
      credit_amount: "100.00",
      threshold_credits: nil,
      purchase_amount_cents: nil,
      invoice_requires_successful_payment: nil,
      billing_cycles: 3,
      priority: 10,
      granted_billing_cycles: 0,
      remaining_billing_cycles: 3,
      created_at: allocation.created_at.iso8601,
      updated_at: allocation.updated_at.iso8601,
      deleted_at: nil
    }
  end

  it "serializes a billing cycle credit allocation with no grant yet" do
    expect(payload).to eq(billing_cycle_payload)
  end

  describe ".listed" do
    subject(:listed) { described_class.listed(catalog_wallet.credit_allocations) }

    let(:older_allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, code: "annual_gpu", created_at: 1.day.ago)
    end

    before do
      older_allocation
      allocation
      create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet:, credit_allocation: older_allocation)
    end

    it "lists the credit allocations newest first, with their grant counts from one grouped column" do
      expect(listed.map(&:code)).to eq(%w[monthly_gpu annual_gpu])
      expect(listed.map { it[:granted_billing_cycles] }).to eq([0, 1])
    end
  end

  context "with grants" do
    let(:cycle_start) { Time.zone.parse("2026-09-01T00:00:00Z") }

    before do
      grant_attributes = {organization:, catalog_wallet:, credit_allocation: allocation}
      create(:catalog_wallet_transaction, :billing_cycle_grant, **grant_attributes, source_cycle_started_at: cycle_start)
      create(:catalog_wallet_transaction, :billing_cycle_grant, :failed, **grant_attributes, source_cycle_started_at: cycle_start + 1.month)
      voided_grant = create(:catalog_wallet_transaction, :billing_cycle_grant, **grant_attributes,
        source_cycle_started_at: cycle_start + 2.months, remaining_credit_amount_cents: 0)
      void = create(:catalog_wallet_transaction, organization:, catalog_wallet:, direction: "outbound", reason: "void",
        purchase_amount_cents: nil, remaining_credit_amount_cents: nil)
      create(:catalog_wallet_consumption, organization:, inbound_transaction: voided_grant, outbound_transaction: void,
        fee: nil, credit_amount_cents: 10_000)
    end

    it "counts the settled and the voided grants, not the failed one" do
      expect(payload).to eq(billing_cycle_payload.merge(granted_billing_cycles: 2, remaining_billing_cycles: 1))
    end

    context "when the credit allocation is loaded with the counts of its list" do
      let(:loaded_allocation) do
        CatalogWalletCreditAllocation.with_granted_billing_cycles.preload(described_class::PRELOADS).find(allocation.id)
      end

      it "renders the same counts without querying the grants again" do
        loaded_allocation
        statements = capture_sql { payload }

        expect(payload).to eq(billing_cycle_payload.merge(granted_billing_cycles: 2, remaining_billing_cycles: 1))
        expect(statements.grep(/catalog_wallet_transactions/)).to eq([])
      end
    end

    context "when the grants exceed the billing cycles" do
      let(:billing_cycles) { 1 }

      it "renders no cycle left" do
        expect(payload).to eq(billing_cycle_payload.merge(billing_cycles: 1, granted_billing_cycles: 2, remaining_billing_cycles: 0))
      end
    end

    context "without billing cycles" do
      let(:billing_cycles) { nil }

      it "renders the grants with no cycle count left" do
        expect(payload).to eq(billing_cycle_payload.merge(billing_cycles: nil, granted_billing_cycles: 2, remaining_billing_cycles: nil))
      end
    end
  end

  context "with a product filter credit allocation" do
    let(:product_filter) { create(:product_filter, organization:, product:, code: "eu_west") }
    let(:allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product: nil, product_filter:,
        code: "monthly_gpu", credit_amount_cents: 10_005, priority: 10, billing_cycles:)
    end

    it "renders the product of the filter and the cents padded to the currency precision" do
      expect(payload).to eq(billing_cycle_payload.merge(product_filter_code: "eu_west", credit_amount: "100.05"))
    end
  end

  context "with an ongoing balance credit allocation" do
    let(:allocation) do
      create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet:, code: "refill",
        credit_amount_cents: 10_000, priority: 10, threshold_amount_cents: 0, purchase_amount_cents: 0,
        invoice_requires_successful_payment: false)
    end

    before do
      create(:catalog_wallet_transaction, organization:, catalog_wallet:, credit_allocation: allocation,
        reason: "credit_allocation", allocation_type: "ongoing_balance")
    end

    it "renders its threshold and purchase price, and no grant count" do
      expect(payload).to eq(
        billing_cycle_payload.merge(
          code: "refill",
          trigger: "ongoing_balance",
          product_code: nil,
          threshold_credits: "0.00",
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          billing_cycles: nil,
          granted_billing_cycles: nil,
          remaining_billing_cycles: nil
        )
      )
    end
  end

  context "with a plan credit allocation" do
    let(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }
    let(:plan_wallet) { create(:plan_wallet, organization:, catalog_plan:, code: "ai_credits") }
    let(:allocation) do
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_gpu",
        credit_amount_cents: 10_000, priority: 10, billing_cycles: 3)
    end
    let(:loaded_allocation) { PlanWalletCreditAllocation.preload(described_class::PLAN_PRELOADS).find(allocation.id) }
    let(:plan_payload) do
      {
        lago_id: allocation.id,
        lago_wallet_id: plan_wallet.id,
        wallet_code: "ai_credits",
        currency: "USD",
        plan_code: "pro",
        code: "monthly_gpu",
        trigger: "billing_cycle",
        product_code: "gpu",
        product_filter_code: nil,
        credit_amount: "100.00",
        threshold_credits: nil,
        purchase_amount_cents: nil,
        invoice_requires_successful_payment: nil,
        billing_cycles: 3,
        priority: 10,
        created_at: allocation.created_at.iso8601,
        updated_at: allocation.updated_at.iso8601,
        deleted_at: nil
      }
    end

    it "names its plan, without grant counts or contract keys" do
      expect(payload).to eq(plan_payload)
    end

    context "with an ongoing balance credit allocation" do
      let(:allocation) do
        create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "refill",
          credit_amount_cents: 10_000, priority: 10, threshold_amount_cents: 0, purchase_amount_cents: 0,
          invoice_requires_successful_payment: false)
      end

      it "renders its threshold and purchase price" do
        expect(payload).to eq(
          plan_payload.merge(
            code: "refill",
            trigger: "ongoing_balance",
            product_code: nil,
            threshold_credits: "0.00",
            purchase_amount_cents: 0,
            invoice_requires_successful_payment: false,
            billing_cycles: nil
          )
        )
      end
    end

    describe ".listed" do
      subject(:listed) { described_class.listed(plan_wallet.credit_allocations) }

      before do
        create_list(:plan_wallet_credit_allocation, allocations_count - 1, organization:, plan_wallet:, product:, created_at: 1.day.ago)
        allocation
      end

      shared_examples "a plan credit allocation list" do
        it "lists the credit allocations newest first, without a grant count, reading each table once" do
          statements = capture_sql { listed.map { described_class.new(it).serialize } }

          expect(listed.size).to eq(allocations_count)
          expect(listed.first.code).to eq("monthly_gpu")
          expect(listed.map { it.has_attribute?(:granted_billing_cycles) }.uniq).to eq([false])
          expect(statements.map { it[/FROM "(\w+)"/, 1] }).to eq(%w[plan_wallet_credit_allocations products plan_wallets catalog_plans])
        end
      end

      context "with one credit allocation" do
        let(:allocations_count) { 1 }

        it_behaves_like "a plan credit allocation list"
      end

      context "with three credit allocations" do
        let(:allocations_count) { 3 }

        it_behaves_like "a plan credit allocation list"
      end
    end
  end

  context "with a JPY wallet" do
    let(:currency) { "JPY" }
    let(:allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, code: "monthly_gpu",
        credit_amount_cents: 100, priority: 10, billing_cycles:)
    end

    it "renders the amount without a fraction" do
      expect(payload).to eq(billing_cycle_payload.merge(currency: "JPY", credit_amount: "100"))
    end
  end

  context "with a KWD wallet" do
    let(:currency) { "KWD" }
    let(:allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, code: "monthly_gpu",
        credit_amount_cents: 1005, priority: 10, billing_cycles:)
    end

    it "renders the amount with three decimals" do
      expect(payload).to eq(billing_cycle_payload.merge(currency: "KWD", credit_amount: "1.005"))
    end
  end

  context "with an MRO wallet" do
    let(:currency) { "MRO" }
    let(:allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet:, product:, code: "monthly_gpu",
        credit_amount_cents: 6, priority: 10, billing_cycles:)
    end

    it "renders the amount from its five subunits per unit" do
      expect(payload).to eq(billing_cycle_payload.merge(currency: "MRO", credit_amount: "1.2")) # 6 / 5
    end
  end
end
