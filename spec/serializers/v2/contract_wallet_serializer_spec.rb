# frozen_string_literal: true

require "rails_helper"

describe V2::ContractWalletSerializer do
  subject(:payload) { described_class.new(contract_wallet, options).serialize }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:customer) { create(:customer, organization:, external_id: "acme", currency: "USD") }
  let_it_be(:contract) { create(:contract, organization:, customer:, external_id: "acme-pro", code: "acme-pro-2026") }

  let(:contract_wallet) do
    create(:catalog_wallet, organization:, customer: wallet_customer, contract: wallet_contract, code: "ai_credits", name: "AI credits",
      invoice_display_name: "Prepaid credits", currency:, tax_application: "tax_on_purchase", priority: 10,
      top_up_min_amount_cents: 1000, top_up_max_amount_cents: 50_000, balance_cents:, ongoing_balance_cents:,
      last_ongoing_balance_sync_at:, terminated_at:, deleted_at:)
  end
  let(:wallet_customer) { customer }
  let(:wallet_contract) { contract }
  let(:currency) { "USD" }
  let(:balance_cents) { 43_000 }
  let(:ongoing_balance_cents) { 41_500 }
  let(:last_ongoing_balance_sync_at) { Time.zone.parse("2026-09-30 08:30:00") }
  let(:terminated_at) { nil }
  let(:deleted_at) { nil }
  let(:options) { {} }
  let(:flat_payload) do
    {
      lago_id: contract_wallet.id,
      lago_contract_id: contract.id,
      external_contract_id: "acme-pro",
      contract_code: "acme-pro-2026",
      external_customer_id: "acme",
      code: "ai_credits",
      name: "AI credits",
      invoice_display_name: "Prepaid credits",
      currency: "USD",
      tax_application: "tax_on_purchase",
      priority: 10,
      scope: [],
      top_up_min_amount_cents: 1000,
      top_up_max_amount_cents: 50_000,
      balance_cents: 43_000,
      ongoing_balance_cents: 41_500,
      credits_balance: "430.00",
      credits_ongoing_balance: "415.00",
      last_ongoing_balance_sync_at: "2026-09-30T08:30:00Z",
      terminated_at: nil,
      created_at: contract_wallet.created_at.iso8601,
      updated_at: contract_wallet.updated_at.iso8601,
      deleted_at: nil
    }
  end

  it "serializes the wallet, open to every fee, with its stored balances" do
    expect(payload).to eq(flat_payload)
  end

  context "when the wallet is empty" do
    let(:balance_cents) { 0 }
    let(:ongoing_balance_cents) { 0 }

    it "renders zero credits with the currency's decimals" do
      expect(payload).to eq(flat_payload.merge(balance_cents: 0, ongoing_balance_cents: 0, credits_balance: "0.00", credits_ongoing_balance: "0.00"))
    end
  end

  context "when the ongoing balance is negative" do
    let(:ongoing_balance_cents) { -1250 }

    it "renders the ongoing credits with a minus sign" do
      expect(payload).to eq(flat_payload.merge(ongoing_balance_cents: -1250, credits_ongoing_balance: "-12.50"))
    end
  end

  context "when the balance exceeds a thousand credits" do
    let(:balance_cents) { 123_456_789 }

    it "renders the credits without a thousands separator" do
      expect(payload).to eq(flat_payload.merge(balance_cents: 123_456_789, credits_balance: "1234567.89"))
    end
  end

  context "when the currency has no decimals" do
    let(:wallet_customer) { create(:customer, organization:, external_id: "tanaka", currency: "JPY") }
    let(:wallet_contract) { create(:contract, organization:, customer: wallet_customer, external_id: "tanaka-pro", code: "tanaka-pro-2026") }
    let(:currency) { "JPY" }
    let(:balance_cents) { 430 }
    let(:ongoing_balance_cents) { 415 }

    it "renders whole credits" do
      expect(payload).to eq(flat_payload.merge(
        lago_contract_id: wallet_contract.id, external_contract_id: "tanaka-pro", contract_code: "tanaka-pro-2026",
        external_customer_id: "tanaka", currency: "JPY", balance_cents: 430, ongoing_balance_cents: 415,
        credits_balance: "430", credits_ongoing_balance: "415"
      ))
    end
  end

  context "when the currency has three decimals" do
    let(:wallet_customer) { create(:customer, organization:, external_id: "alsabah", currency: "KWD") }
    let(:wallet_contract) { create(:contract, organization:, customer: wallet_customer, external_id: "alsabah-pro", code: "alsabah-pro-2026") }
    let(:currency) { "KWD" }
    let(:balance_cents) { 430_000 }
    let(:ongoing_balance_cents) { 415_000 }

    it "renders credits with three decimals" do
      expect(payload).to eq(flat_payload.merge(
        lago_contract_id: wallet_contract.id, external_contract_id: "alsabah-pro", contract_code: "alsabah-pro-2026",
        external_customer_id: "alsabah", currency: "KWD", balance_cents: 430_000, ongoing_balance_cents: 415_000,
        credits_balance: "430.000", credits_ongoing_balance: "415.000"
      ))
    end
  end

  context "when the application sets default money formatting rules" do
    before { allow(Money).to receive(:default_formatting_rules).and_return(no_cents_if_whole: true, sign_positive: true) }

    it "renders the credits with the currency's decimals and no sign" do
      expect(payload).to eq(flat_payload)
    end
  end

  context "when the ongoing balance was never synced" do
    let(:last_ongoing_balance_sync_at) { nil }

    it "renders the balance as the ongoing balance and a null sync timestamp" do
      expect(payload).to eq(flat_payload.merge(ongoing_balance_cents: 43_000, credits_ongoing_balance: "430.00", last_ongoing_balance_sync_at: nil))
    end
  end

  context "when the wallet is terminated" do
    let(:terminated_at) { Time.zone.parse("2026-10-01 10:00:00") }

    it "includes the termination timestamp" do
      expect(payload).to eq(flat_payload.merge(terminated_at: "2026-10-01T10:00:00Z"))
    end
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
      ].each_with_index.reverse_each do |target, index|
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, created_at: index.minutes.from_now, **target)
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
        create(:catalog_wallet_selector, organization:, catalog_wallet: contract_wallet, created_at: index.minutes.from_now, **target)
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
      create(:catalog_wallet_applied_tax, organization:, catalog_wallet: contract_wallet, tax: gst, created_at: 2.days.ago)
      create(:catalog_wallet_applied_tax, organization:, catalog_wallet: contract_wallet, tax: vat, created_at: 1.day.ago)
      create(:catalog_wallet_applied_tax, organization:, catalog_wallet: contract_wallet, tax: create(:tax, organization:, deleted_at: Time.current))
    end

    it "orders simultaneous tax links by descending ID with or without preloading" do
      links = contract_wallet.applied_taxes.where(tax: [vat, gst]).order(id: :desc)
      links.each { |link| link.update!(created_at: contract_wallet.created_at) }
      expected = links.map { |link| V2::TaxSerializer.new(link.tax).serialize }

      expect(described_class.new(contract_wallet, options).serialize[:taxes]).to eq(expected)
      ActiveRecord::Associations::Preloader.new(records: [contract_wallet], associations: {applied_taxes: :tax}).call
      expect(payload[:taxes]).to eq(expected)
    end

    it "keeps the same order when a webhook batch preloads taxes" do
      ActiveRecord::Associations::Preloader.new(records: [contract_wallet], associations: {applied_taxes: :tax}).call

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
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "monthly_gpu",
        credit_amount_cents: 10_000, priority: 10, billing_cycles: 3, created_at: 2.days.ago)
    end
    let(:refill_allocation) do
      create(:catalog_wallet_credit_allocation, :ongoing_balance, organization:, catalog_wallet: contract_wallet, code: "refill",
        credit_amount_cents: 5_000, priority: 20, threshold_amount_cents: 0, purchase_amount_cents: 0,
        invoice_requires_successful_payment: false, created_at: 1.day.ago)
    end
    let(:deleted_allocation) do
      create(:catalog_wallet_credit_allocation, organization:, catalog_wallet: contract_wallet, product:, code: "old_gpu",
        deleted_at: Time.current)
    end
    let(:grant) do
      create(:catalog_wallet_transaction, :billing_cycle_grant, organization:, catalog_wallet: contract_wallet,
        credit_allocation: monthly_allocation)
    end
    let(:allocations) { [monthly_allocation, refill_allocation, deleted_allocation, grant] }

    before { allocations }

    it "embeds the kept credit allocations, newest first, with their grant counts" do
      expect(payload.except(:credit_allocations)).to eq(flat_payload)
      expect(payload[:credit_allocations]).to eq([
        {
          lago_id: refill_allocation.id,
          lago_wallet_id: contract_wallet.id,
          wallet_code: "ai_credits",
          currency: "USD",
          lago_contract_id: contract.id,
          external_contract_id: "acme-pro",
          contract_code: "acme-pro-2026",
          external_customer_id: "acme",
          code: "refill",
          trigger: "ongoing_balance",
          product_code: nil,
          product_filter_code: nil,
          credit_amount: "50.00",
          threshold_credits: "0.00",
          purchase_amount_cents: 0,
          invoice_requires_successful_payment: false,
          billing_cycles: nil,
          priority: 20,
          granted_billing_cycles: nil,
          remaining_billing_cycles: nil,
          created_at: refill_allocation.created_at.iso8601,
          updated_at: refill_allocation.updated_at.iso8601,
          deleted_at: nil
        },
        {
          lago_id: monthly_allocation.id,
          lago_wallet_id: contract_wallet.id,
          wallet_code: "ai_credits",
          currency: "USD",
          lago_contract_id: contract.id,
          external_contract_id: "acme-pro",
          contract_code: "acme-pro-2026",
          external_customer_id: "acme",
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
          granted_billing_cycles: 1,
          remaining_billing_cycles: 2,
          created_at: monthly_allocation.created_at.iso8601,
          updated_at: monthly_allocation.updated_at.iso8601,
          deleted_at: nil
        }
      ])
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
      before { create(:item_metadata, organization:, owner: contract_wallet, value: {"team" => "growth"}) }

      it "embeds its content" do
        expect(payload).to eq(flat_payload.merge(metadata: {"team" => "growth"}))
      end
    end
  end
end
