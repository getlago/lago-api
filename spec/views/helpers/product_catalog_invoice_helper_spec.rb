# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProductCatalogInvoiceHelper do
  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, organization:, customer:, number: "INV-001", purchase_order_number: nil) }
  let(:contract) { create(:contract, organization:, customer:, name: "Platform", purchase_order_number: "PO-42") }
  let(:billing_timezone) { nil }

  let(:infrastructure) { create(:product_category, organization:, name: "Infrastructure", invoice_display_name: nil) }
  let(:compute) { create(:product, organization:, product_category: infrastructure, name: "Compute") }
  let(:analytics) { create(:product, organization:, product_category: infrastructure, name: "Analytics") }
  let(:transfer) { create(:product, organization:, product_category: nil, name: "Data transfer") }
  let(:eu) { create(:product_filter, organization:, product: compute, invoice_display_name: "Compute EU") }

  let(:graduated_percentage_details) do
    {
      "graduated_percentage_ranges" => [
        {"from_value" => 0, "to_value" => 100, "rate" => "2.0", "units" => "100.0", "flat_unit_amount" => "1.0", "per_unit_total_amount" => "2.0"},
        {"from_value" => 100, "to_value" => nil, "rate" => "1.0", "units" => "50.0", "flat_unit_amount" => "0.0", "per_unit_total_amount" => "0.5"}
      ]
    }
  end

  let(:wallet) do
    create(:catalog_wallet, organization:, customer:, contract:, name: wallet_name, invoice_display_name: wallet_display_name)
  end
  let(:wallet_name) { "Main credits" }
  let(:wallet_display_name) { "API credits" }
  let(:entry) do
    create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet, purchase_amount_cents: 8_000, credit_amount_cents: 10_000)
  end
  let(:purchase_invoice) { create(:invoice, :credit_purchase, organization:, customer:, currency: "EUR") }
  let(:purchase_fee) do
    create(
      :credit_purchase_fee,
      organization:,
      invoice: purchase_invoice,
      wallet_transaction: entry,
      invoice_display_name: nil,
      amount_cents: 8_000,
      precise_amount_cents: 8_000,
      amount_currency: "EUR",
      units: 100,
      precise_unit_amount: 0.8,
      unit_amount_cents: 80
    )
  end

  before do
    product_fee(compute, amount_cents: 1_000)
    product_fee(compute, amount_cents: 500, product_filter: eu)
    product_fee(analytics, amount_cents: 300)
    product_fee(transfer, amount_cents: 700, amount_details: graduated_percentage_details)
  end

  def product_fee(
    product,
    amount_cents:,
    product_filter: nil,
    amount_details: {},
    true_up_parent_fee: nil,
    hidden: false,
    fee_invoice: invoice,
    pay_in_advance: false,
    pay_in_advance_event_transaction_id: nil
  )
    rate_card = if hidden
      create(:rate_card, :advance, organization:, product:, product_filter:, display_on_invoice: false)
    else
      create(:rate_card, organization:, product:, product_filter:)
    end
    contract_rate_card = create(:contract_rate_card, organization:, contract:, rate_card:, billing_timezone:)

    create(
      :fee,
      invoice: fee_invoice,
      pay_in_advance:,
      pay_in_advance_event_transaction_id:,
      subscription: nil,
      fee_type: "product",
      invoiceable_type: "Product",
      invoiceable_id: product.id,
      invoice_display_name: nil,
      contract:,
      contract_rate_card:,
      rate_card_rate: create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card),
      product_filter:,
      amount_cents:,
      amount_details:,
      true_up_parent_fee:,
      properties: {"from_datetime" => "2026-10-01T00:00:00Z", "to_datetime" => "2026-10-31T23:59:59Z"}
    )
  end

  describe ".summary_lines" do
    subject(:lines) { described_class.summary_lines(invoice) }

    it "lists categories first, then standalone products" do
      expect(lines.map { [it.name, it.amount_cents] }).to eq([["Infrastructure", 1_800], ["Data transfer", 700]])
    end
  end

  describe ".contract_blocks" do
    subject(:block) { described_class.contract_blocks(invoice).sole }

    it "titles the block with the contract, the invoice and the purchase order" do
      expect(block.title).to eq("Platform - Invoice INV-001 - PO-42")
    end

    context "with a contract without a plan or a name" do
      let(:contract) { create(:contract, organization:, customer:, name: nil, code: "acme-annual", purchase_order_number: "PO-42") }

      it "titles the block with the contract code" do
        expect(block.title).to eq("acme-annual - Invoice INV-001 - PO-42")
      end
    end

    context "with a plan-based contract without a name" do
      let(:catalog_plan) { create(:catalog_plan, organization:, name: "Growth", invoice_display_name: "Growth plan") }
      let(:contract) { create(:contract, organization:, customer:, name: nil, catalog_plan:, code: "acme-annual", purchase_order_number: "PO-42") }

      it "titles the block with the plan" do
        expect(block.title).to eq("Growth plan - Invoice INV-001 - PO-42")
      end
    end

    it "groups by category, product and filter, sorted by name" do
      category, standalone = block.sections

      expect(category.name).to eq("Infrastructure")
      expect(category.products.map(&:name)).to eq(%w[Analytics Compute])
      expect(category.products.last.filters.map(&:name)).to eq(["Compute EU"])
      expect(category.products.map(&:amount_cents)).to eq([300, 1_500])
      expect(standalone.name).to be_nil
      expect(standalone.products.map(&:name)).to eq(["Data transfer"])
      expect(standalone.amount_cents).to eq(700)
    end

    context "with a paid-in-advance fee regrouped on this invoice" do
      before { product_fee(transfer, amount_cents: 250, hidden: true) }

      it "includes it in the summary and the details" do
        expect(described_class.summary_lines(invoice).map { [it.name, it.amount_cents] }).to eq([["Infrastructure", 1_800], ["Data transfer", 950]])
        expect(block.sections.last.products.sole.fees.map(&:amount_cents)).to contain_exactly(700, 250)
      end
    end

    context "with a true-up on a filtered fee" do
      before { product_fee(compute, amount_cents: 200, true_up_parent_fee: invoice.fees.find_by(amount_cents: 500)) }

      it "lists the true-up under the filter of the fee it tops up" do
        compute_node = block.sections.first.products.last

        expect(compute_node.fees.map(&:amount_cents)).to eq([1_000])
        expect(compute_node.filters.sole.fees.map(&:amount_cents)).to eq([500, 200])
      end
    end

    context "with true-ups on several fees of one product" do
      before do
        second_fee = product_fee(analytics, amount_cents: 400)
        product_fee(analytics, amount_cents: 60, true_up_parent_fee: second_fee)
        product_fee(analytics, amount_cents: 30, true_up_parent_fee: invoice.fees.find_by(amount_cents: 300))
      end

      it "lists each true-up right after the fee it tops up" do
        fees = block.sections.first.products.first.fees

        expect(fees.size).to eq(4)
        fees.each_with_index.select { |fee, _| fee.true_up_parent_fee_id }.each do |true_up, index|
          expect(fees[index - 1].id).to eq(true_up.true_up_parent_fee_id)
        end
      end
    end
  end

  describe ".detail_rows" do
    subject(:rows) { described_class.detail_rows(section, "EUR") }

    let(:category_section) { described_class.contract_blocks(invoice).sole.sections.first }
    let(:standalone_section) { described_class.contract_blocks(invoice).sole.sections.last }

    context "with a category section" do
      let(:section) { category_section }

      it "nests products, periods and filters under the category" do
        expect(rows.map { [it.kind, it.indent, it.label] }).to eq([
          [:category, 0, "Infrastructure"],
          [:product, 1, "Analytics"],
          [:segment, 2, described_class.period_label(invoice.fees.find_by(amount_cents: 300))],
          [:product, 1, "Compute"],
          [:segment, 2, described_class.period_label(invoice.fees.find_by(amount_cents: 1_000))],
          [:filter, 2, "Compute EU"],
          [:segment, 3, described_class.period_label(invoice.fees.find_by(amount_cents: 500))]
        ])
        expect(rows.first.amount).to eq(MoneyHelper.format(Money.new(1_800, "EUR")))
        expect(rows.fourth.amount).to eq(MoneyHelper.format(Money.new(1_500, "EUR")))
      end

      context "when the cards fall back to the customer's billing entity timezone" do
        let(:billing_entity) { create(:billing_entity, organization:, timezone: "America/New_York") }
        let(:customer) { create(:customer, organization:, billing_entity:, timezone: nil) }

        it "labels the periods without querying after the section is loaded" do
          section

          queries = capture_sql do
            labels = rows.select { it.kind == :segment }.map(&:label)

            expect(labels).to eq(["From 30 Sep to 31 Oct 2026"] * 3)
          end

          expect(queries).to be_empty
        end
      end
    end

    context "with standalone products" do
      let(:section) { standalone_section }

      it "starts products at the top level and adds tier lines below their period" do
        expect(rows.map { [it.kind, it.indent] }).to eq([
          [:product, 0],
          [:segment, 1],
          [:fee_detail, 2],
          [:fee_detail, 2],
          [:fee_detail, 2]
        ])
      end
    end
  end

  describe ".tiers by rate model" do
    subject(:lines) { described_class.tiers(fee).map { [it.label, it.units.to_s, it.unit_price, it.amount] } }

    let(:fee) do
      build_stubbed(
        :fee,
        amount_currency: "EUR",
        amount_cents:,
        units:,
        amount_details:,
        rate_card_rate: build_stubbed(:rate_card_rate, rate_model:)
      )
    end
    let(:amount_cents) { 0 }
    let(:units) { 0 }

    context "with a volume rate" do
      let(:rate_model) { "volume" }
      let(:units) { 3 }
      let(:amount_details) { {"per_unit_amount" => "400.0", "flat_unit_amount" => "100.0", "per_unit_total_amount" => "1200.0"} }

      it "lists the per-unit fee and the flat fee for all units" do
        expect(lines).to eq([
          ["Fee per unit", "3", "€400.00", "€1,200.00"],
          ["Flat fee for all units", "1", "€100.00", "€100.00"]
        ])
      end

      context "without a flat fee" do
        let(:amount_details) { {"per_unit_amount" => "400.0", "flat_unit_amount" => "0.0", "per_unit_total_amount" => "1200.0"} }

        it { is_expected.to be_empty }
      end
    end

    context "with a package rate" do
      let(:rate_model) { "package" }
      let(:amount_cents) { 18_000 }
      let(:amount_details) { {"free_units" => "500.0", "paid_units" => "11845.0", "per_package_size" => 1000, "per_package_unit_amount" => "15.0"} }

      it "lists the free units and the fee per package" do
        expect(lines).to eq([
          ["Free units for the first 500", "500", "€0.00", "€0.00"],
          ["Fee per package", "11845", "€15.00 per 1000", "€180.00"]
        ])
      end
    end

    context "with a percentage rate" do
      let(:rate_model) { "percentage" }
      let(:amount_details) do
        {
          "rate" => "2.9", "paid_units" => "1250.0", "free_units" => "100.0", "free_events" => 2, "paid_events" => 3,
          "fixed_fee_unit_amount" => "0.3", "fixed_fee_total_amount" => "0.9", "per_unit_total_amount" => "36.25",
          "min_max_adjustment_total_amount" => "1.5"
        }
      end

      it "lists free units, the rate, the fixed fee and the min/max adjustment" do
        expect(lines).to eq([
          ["Free units for 2 transactions", "100", "€0.00", "€0.00"],
          ["Rate on the amount", "1250", "2.9%", "€36.25"],
          ["Fixed fee per transaction", "3", "€0.30", "€0.90"],
          ["Adjustment for min/max per transaction", "1", "€1.50", "€1.50"]
        ])
      end
    end

    context "with a standard rate" do
      let(:rate_model) { "standard" }
      let(:amount_details) { {} }

      it { is_expected.to be_empty }
    end
  end

  describe ".fee_rows" do
    subject(:rows) { described_class.fee_rows([fee], 2).map { [it.kind, it.indent] } }

    let(:fee) do
      build_stubbed(
        :fee,
        amount_currency: "EUR",
        units: 3,
        amount_details: {"per_unit_amount" => "400.0", "flat_unit_amount" => "100.0", "per_unit_total_amount" => "1200.0"},
        rate_card_rate: build_stubbed(:rate_card_rate, rate_model: "volume"),
        pricing_unit_usage:,
        properties: {"from_datetime" => "2026-10-01T00:00:00Z", "to_datetime" => "2026-10-31T23:59:59Z"},
        invoice: build_stubbed(:invoice, customer: build_stubbed(:customer))
      )
    end
    let(:pricing_unit_usage) { nil }

    it "nests the details one level under the period" do
      expect(rows).to eq([[:segment, 2], [:fee_detail, 3], [:fee_detail, 3]])
    end

    context "with a pricing unit" do
      let(:pricing_unit_usage) { build_stubbed(:pricing_unit_usage, short_name: "CR", conversion_rate: 0.5) }

      it "shows the conversion first and nests the details one level deeper" do
        expect(rows).to eq([[:segment, 2], [:conversion, 3], [:fee_detail, 4], [:fee_detail, 4]])
      end
    end
  end

  describe "#single_event_fee?" do
    subject(:single_event_fee) { described_class.new(event_invoice).single_event_fee? }

    let(:event_invoice) { create(:invoice, organization:, customer:, invoice_type:) }
    let(:invoice_type) { :contract }
    let(:event_transaction_id) { "evt-1" }

    before do
      product_fee(compute, amount_cents: 400, fee_invoice: event_invoice, pay_in_advance: true, pay_in_advance_event_transaction_id: event_transaction_id)
    end

    it { is_expected.to be(true) }

    context "when the fee bills its period in advance" do
      let(:event_transaction_id) { nil }

      it { is_expected.to be(false) }
    end

    context "when the invoice regroups paid fees" do
      let(:invoice_type) { :advance_charges }

      it { is_expected.to be(false) }
    end

    context "with several fees" do
      before { product_fee(analytics, amount_cents: 100, fee_invoice: event_invoice, pay_in_advance: true, pay_in_advance_event_transaction_id: "evt-2") }

      it { is_expected.to be(false) }
    end
  end

  describe ".conversion_row" do
    subject(:row) { described_class.conversion_row(fee, 2) }

    let(:fee) { build_stubbed(:fee, amount_cents: 150_000, amount_currency: "EUR", pricing_unit_usage:) }
    let(:pricing_unit_usage) { build_stubbed(:pricing_unit_usage, short_name: "CR", conversion_rate: 0.5) }

    it "shows the conversion rate and the amount in the invoice currency" do
      expect(row.label).to eq("Conversion rate: 1 CR = €0.50")
      expect(row.amount).to eq("€1,500.00")
    end

    context "without a pricing unit" do
      let(:pricing_unit_usage) { nil }

      it { is_expected.to be_nil }
    end
  end

  describe ".range_label" do
    it "names the first, next and remaining tiers by their upper bound" do
      expect(described_class.range_label(:fee, {"from_value" => 0, "to_value" => 10})).to eq("Fee for first 10 units")
      expect(described_class.range_label(:fee, {"from_value" => 10, "to_value" => 50})).to eq("Fee for units up to 50")
      expect(described_class.range_label(:fee, {"from_value" => 50, "to_value" => nil})).to eq("Fee for remaining units")
      expect(described_class.range_label(:flat_fee, {"from_value" => 10, "to_value" => 50})).to eq("Flat fee for units up to 50")
    end
  end

  describe ".tiers" do
    subject(:tiers) { described_class.tiers(invoice.fees.find_by(amount_cents: 700)) }

    it "lists per-unit tiers, then flat fees" do
      expect(tiers.map(&:label)).to eq(
        [
          "Fee for first 100 units",
          "Fee for remaining units",
          "Flat fee for first 100 units"
        ]
      )
      expect(tiers.map(&:unit_price)).to eq(["2%", "1%", "€1.00"])
    end

    context "without graduated ranges" do
      subject(:tiers) { described_class.tiers(invoice.fees.find_by(amount_cents: 300)) }

      it { is_expected.to eq([]) }
    end
  end

  describe "queries" do
    def contract_blocks_query_count
      capture_sql { described_class.contract_blocks(Invoice.find(invoice.id)) }.size
    end

    def unnamed_contract_fee(amount_cents)
      unnamed_contract = create(:contract, organization:, customer:, name: nil, catalog_plan: create(:catalog_plan, organization:))
      rate_card = create(:rate_card, organization:, product: analytics)
      contract_rate_card = create(:contract_rate_card, organization:, contract: unnamed_contract, rate_card:)

      create(
        :fee,
        invoice:,
        subscription: nil,
        fee_type: "product",
        invoiceable: analytics,
        invoice_display_name: nil,
        contract: unnamed_contract,
        contract_rate_card:,
        rate_card_rate: create(:rate_card_rate, organization:, rate_card: contract_rate_card.rate_card),
        amount_cents:,
        properties: {"from_datetime" => "2026-10-01T00:00:00Z", "to_datetime" => "2026-10-31T23:59:59Z"}
      )
    end

    it "does not grow with true-ups and contracts" do
      product_fee(compute, amount_cents: 50, true_up_parent_fee: invoice.fees.find_by(amount_cents: 1_000))
      unnamed_contract_fee(200)
      contract_blocks_query_count # Warm model schema metadata before comparing query counts.
      baseline = contract_blocks_query_count

      product_fee(analytics, amount_cents: 30, true_up_parent_fee: invoice.fees.find_by(amount_cents: 300))
      unnamed_contract_fee(250)

      expect(contract_blocks_query_count).to eq(baseline)
    end
  end

  describe ".period_label" do
    subject(:label) { described_class.period_label(invoice.fees.find_by(amount_cents: 300)) }

    it "uses the fee boundaries in the customer timezone" do
      expect(label).to eq("From 1 Oct to 31 Oct 2026")
    end

    context "when the customer moved to another timezone after the card captured its own" do
      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
      let(:billing_timezone) { "UTC" }

      it "uses the fee boundaries in the card's billing timezone" do
        expect(label).to eq("From 1 Oct to 31 Oct 2026")
      end
    end

    context "when the card has no billing timezone" do
      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }

      it "falls back to the customer timezone" do
        expect(label).to eq("From 30 Sep to 31 Oct 2026")
      end
    end

    context "when the fee has no contract rate card" do
      subject(:label) { described_class.period_label(fee) }

      let(:customer) { create(:customer, organization:, timezone: "America/New_York") }
      let(:fee) do
        build(:fee, invoice:, contract: nil, contract_rate_card: nil,
          properties: {"from_datetime" => "2026-10-01T00:00:00Z", "to_datetime" => "2026-10-31T23:59:59Z"})
      end

      it "uses the customer timezone" do
        expect(label).to eq("From 30 Sep to 31 Oct 2026")
      end
    end

    context "with a true-up fee" do
      subject(:label) { described_class.period_label(true_up_fee) }

      let(:true_up_fee) { product_fee(analytics, amount_cents: 50, true_up_parent_fee: invoice.fees.find_by(amount_cents: 300)) }

      it "names the true-up after its parent" do
        expect(label).to eq("Analytics - True-up")
      end
    end

    context "when the fee has no billing period" do
      before { invoice.fees.find_by(amount_cents: 300).update!(properties: {"from_datetime" => nil}) }

      it "returns an empty label" do
        expect(label).to eq("")
      end
    end
  end

  describe ".credit_purchase_label" do
    subject(:label) { described_class.credit_purchase_label(purchase_fee) }

    it "names the wallet by its invoice display name" do
      expect(label).to eq("Prepaid credits - API credits")
    end

    context "when the wallet has no invoice display name" do
      let(:wallet_display_name) { nil }

      it "names the wallet by its name" do
        expect(label).to eq("Prepaid credits - Main credits")
      end

      context "when the wallet has no name" do
        let(:wallet_name) { nil }

        it "falls back to the prepaid credits label" do
          expect(label).to eq("Prepaid credits")
        end
      end
    end
  end

  describe ".credit_purchase_fees" do
    subject(:credit_purchase_fees) { described_class.credit_purchase_fees(purchase_invoice) }

    let(:first_purchase_fee) { credit_purchase_fee(purchase_invoice, created_at: 2.days.ago) }
    let(:second_purchase_fee) { credit_purchase_fee(purchase_invoice, created_at: 1.day.ago) }

    def credit_purchase_fee(fee_invoice, created_at:)
      fee_entry = create(:catalog_wallet_transaction, :pending, organization:, catalog_wallet: wallet)
      create(:credit_purchase_fee, organization:, invoice: fee_invoice, wallet_transaction: fee_entry, created_at:)
    end

    before do
      second_purchase_fee
      first_purchase_fee
    end

    it "lists the purchase fees of the invoice by creation date" do
      expect(credit_purchase_fees).to eq([first_purchase_fee, second_purchase_fee])
    end

    it "preloads the wallet each purchase fee is labelled with" do
      fees = credit_purchase_fees

      queries = capture_sql { fees.each { described_class.credit_purchase_label(it) } }

      expect(queries).to be_empty
    end

    context "when the invoice also holds a product fee" do
      before { product_fee(compute, amount_cents: 400, fee_invoice: purchase_invoice) }

      it "leaves the product fee out" do
        expect(credit_purchase_fees).to eq([first_purchase_fee, second_purchase_fee])
      end
    end

    context "when another invoice holds a purchase fee" do
      before { credit_purchase_fee(create(:invoice, :credit_purchase, organization:, customer:), created_at: Time.current) }

      it "leaves the other invoice's fee out" do
        expect(credit_purchase_fees).to eq([first_purchase_fee, second_purchase_fee])
      end
    end
  end

  describe ".credit_purchase_rows" do
    subject(:rows) { described_class.credit_purchase_rows(purchase_invoice) }

    before { purchase_fee }

    it "lists one segment row per purchase fee" do
      expect(rows).to eq([
        described_class::Row.new(
          kind: :segment,
          indent: 0,
          label: "Prepaid credits - API credits",
          units: "100",
          unit_price: "€0.80",
          amount: "€80.00"
        )
      ])
    end

    context "when the invoice also holds a product fee" do
      before { product_fee(compute, amount_cents: 400, fee_invoice: purchase_invoice) }

      it "lists the purchase fee only" do
        expect(rows.map(&:label)).to eq(["Prepaid credits - API credits"])
      end
    end
  end
end
