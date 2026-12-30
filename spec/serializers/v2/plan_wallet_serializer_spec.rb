# frozen_string_literal: true

require "rails_helper"

describe V2::PlanWalletSerializer do
  subject(:payload) { described_class.new(plan_wallet, options).serialize }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:catalog_plan) { create(:catalog_plan, organization:, code: "pro", currency: "USD") }

  let(:plan_wallet) do
    create(:plan_wallet, organization:, catalog_plan:, code: "ai_credits", name: "AI credits",
      invoice_display_name: "Prepaid credits", currency: "USD", tax_application: "tax_on_purchase",
      priority: 10, top_up_min_amount_cents: 1000, top_up_max_amount_cents: 50_000, deleted_at:)
  end
  let(:deleted_at) { nil }
  let(:options) { {} }
  let(:flat_payload) do
    {
      lago_id: plan_wallet.id,
      plan_code: "pro",
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "Prepaid credits",
      currency: "USD",
      tax_application: "tax_on_purchase",
      priority: 10,
      scope: [],
      top_up_min_amount_cents: 1000,
      top_up_max_amount_cents: 50_000,
      created_at: plan_wallet.created_at.iso8601,
      updated_at: plan_wallet.updated_at.iso8601,
      deleted_at: nil
    }
  end

  it "serializes the wallet template, open to every fee" do
    expect(payload).to eq(flat_payload)
  end

  context "when the wallet is deleted" do
    let(:deleted_at) { Time.zone.parse("2026-10-01 10:00:00") }

    it "includes the deletion timestamp" do
      expect(payload).to eq(flat_payload.merge(deleted_at: "2026-10-01T10:00:00Z"))
    end
  end

  context "with selectors" do
    let(:api_calls) { create(:product, organization:, code: "api_calls") }
    let(:storage) { create(:product, organization:, code: "storage") }
    let(:premium_model) { create(:product_filter, organization:, product: api_calls, code: "premium_model") }
    let(:batch_model) { create(:product_filter, organization:, product: api_calls, code: "batch_model") }

    before do
      [
        {selector_type: "fee_type", fee_type: "metered"},
        {selector_type: "product_filters", fee_type: nil, product_filter: premium_model},
        {selector_type: "product", fee_type: nil, product: api_calls, with_product_filters: true},
        {selector_type: "fee_type", fee_type: "fixed"},
        {selector_type: "product_filters", fee_type: nil, product_filter: batch_model},
        {selector_type: "product", fee_type: nil, product: storage, with_product_filters: false}
      ].each_with_index do |target, index|
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, created_at: index.minutes.from_now, **target)
      end
    end

    it "groups them per target, in the order their first selector was added" do
      expect(payload).to eq(flat_payload.merge(scope: [
        {type: "contract", fee_types: %w[metered fixed]},
        {type: "contract", product_code: "api_calls", product_filter_codes: %w[premium_model batch_model]},
        {type: "contract", product_code: "api_calls", with_product_filters: true},
        {type: "contract", product_code: "storage", with_product_filters: false}
      ]))
    end

    it "loads the products in one query" do
      product_queries = 0
      counter = lambda do |_name, _start, _finish, _id, payload|
        product_queries += 1 if payload[:sql].include?('FROM "products"')
      end

      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { payload }

      expect(payload[:scope].count { it.key?(:with_product_filters) }).to eq(2)
      expect(product_queries).to eq(1)
    end
  end

  context "with filters of two products" do
    let(:api_calls) { create(:product, organization:, code: "api_calls") }
    let(:storage) { create(:product, organization:, code: "storage") }
    let(:premium_model) { create(:product_filter, organization:, product: api_calls, code: "premium_model") }
    let(:batch_model) { create(:product_filter, organization:, product: api_calls, code: "batch_model") }
    let(:region) { create(:product_filter, organization:, product: storage, code: "region") }

    before do
      [premium_model, region, batch_model].each_with_index do |product_filter, index|
        target = {selector_type: "product_filters", fee_type: nil, product_filter:}
        create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet:, created_at: index.minutes.from_now, **target)
      end
    end

    it "keeps the filters of each product in their own entry" do
      expect(payload).to eq(flat_payload.merge(scope: [
        {type: "contract", product_code: "api_calls", product_filter_codes: %w[premium_model batch_model]},
        {type: "contract", product_code: "storage", product_filter_codes: ["region"]}
      ]))
    end
  end

  context "with the taxes expansion" do
    let(:options) { {includes: %i[taxes]} }
    let(:vat) { create(:tax, organization:) }
    let(:gst) { create(:tax, organization:) }

    before do
      create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet:, tax: gst, created_at: 2.days.ago)
      create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet:, tax: vat, created_at: 1.day.ago)
      create(:catalog_wallet_applied_tax, :plan_level, organization:, plan_wallet:, tax: create(:tax, organization:, deleted_at: Time.current))
    end

    it "orders simultaneous tax links by descending ID with or without preloading" do
      links = plan_wallet.applied_taxes.where(tax: [vat, gst]).order(id: :desc)
      links.each { |link| link.update!(created_at: plan_wallet.created_at) }
      expected = links.map { |link| V2::TaxSerializer.new(link.tax).serialize }

      expect(described_class.new(plan_wallet, options).serialize[:taxes]).to eq(expected)
      ActiveRecord::Associations::Preloader.new(records: [plan_wallet], associations: {applied_taxes: :tax}).call
      expect(payload[:taxes]).to eq(expected)
    end

    it "keeps the same order when a webhook batch preloads taxes" do
      ActiveRecord::Associations::Preloader.new(records: [plan_wallet], associations: {applied_taxes: :tax}).call

      expect(payload[:taxes]).to eq([vat, gst].map { V2::TaxSerializer.new(it).serialize })
    end

    it "embeds the kept taxes, the latest linked first" do
      expect(payload).to eq(flat_payload.merge(taxes: [vat, gst].map { V2::TaxSerializer.new(it).serialize }))
    end
  end

  context "with the credit_allocations expansion" do
    let(:options) { {includes: %i[credit_allocations]} }
    let(:product) { create(:product, organization:, code: "gpu") }
    let(:monthly_allocation) do
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "monthly_gpu",
        credit_amount_cents: 10_000, priority: 10, billing_cycles: 3, created_at: 2.days.ago)
    end
    let(:refill_allocation) do
      create(:plan_wallet_credit_allocation, :ongoing_balance, organization:, plan_wallet:, code: "refill",
        credit_amount_cents: 5_000, priority: 20, threshold_amount_cents: 0, purchase_amount_cents: 0,
        invoice_requires_successful_payment: false, created_at: 1.day.ago)
    end
    let(:deleted_allocation) do
      create(:plan_wallet_credit_allocation, organization:, plan_wallet:, product:, code: "old_gpu", deleted_at: Time.current)
    end
    let(:allocations) { [monthly_allocation, refill_allocation, deleted_allocation] }

    before { allocations }

    it "embeds the kept credit allocations in the plan shape, newest first" do
      expect(payload.except(:credit_allocations)).to eq(flat_payload)
      expect(payload[:credit_allocations].map { it[:code] }).to eq(%w[refill monthly_gpu])
      expect(payload[:credit_allocations].last).to eq(
        lago_id: monthly_allocation.id,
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
        created_at: monthly_allocation.created_at.iso8601,
        updated_at: monthly_allocation.updated_at.iso8601,
        deleted_at: nil
      )
    end

    context "when the wallet has no credit allocations" do
      let(:allocations) { [] }

      it "embeds an empty list" do
        expect(payload).to eq(flat_payload.merge(credit_allocations: []))
      end
    end
  end

  context "with the metadata expansion" do
    let(:options) { {includes: %i[metadata]} }

    it "embeds a null when the wallet has none" do
      expect(payload).to eq(flat_payload.merge(metadata: nil))
    end

    context "when the wallet has metadata" do
      before { create(:item_metadata, organization:, owner: plan_wallet, value: {"team" => "growth"}) }

      it "embeds its content" do
        expect(payload).to eq(flat_payload.merge(metadata: {"team" => "growth"}))
      end
    end
  end
end
