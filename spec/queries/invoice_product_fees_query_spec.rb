# frozen_string_literal: true

require "rails_helper"

RSpec.describe InvoiceProductFeesQuery do
  subject(:result) { described_class.call(organization:, search_term:, pagination:, filters:) }

  let(:organization) { create(:organization) }
  let(:customer) { create(:customer, organization:) }
  let(:invoice) { create(:invoice, organization:, customer:) }
  let(:search_term) { nil }
  let(:pagination) { nil }
  let(:filters) { {invoice_id: invoice.id} }

  let(:annual) { create(:contract, organization:, customer:, name: "Bistro annual") }
  let(:catering) { create(:contract, organization:, customer:, name: "Bistro catering") }

  let(:food) { create(:product_category, organization:, name: "Food", invoice_display_name: nil) }
  let(:salad) { create(:product, organization:, product_category: food, name: "Salad", code: "salad", invoice_display_name: nil) }
  let(:hamburger) { create(:product, organization:, product_category: food, name: "Hamburger", code: "hamburger", invoice_display_name: nil) }
  let(:wine) { create(:product, :fixed, :standalone, organization:, name: "Wine", code: "wine", invoice_display_name: nil) }
  let(:caesar) { create(:product_filter, organization:, product: salad, name: "Caesar", code: "caesar", invoice_display_name: nil) }
  let(:caprese) { create(:product_filter, organization:, product: salad, name: "Caprese", code: "caprese", invoice_display_name: nil) }

  let(:catering_hamburger) { product_fee(catering, hamburger, amount_cents: 6_000) }

  before do
    product_fee(catering, salad, amount_cents: 6_001)
    product_fee(catering, hamburger, amount_cents: 3_000, true_up_parent_fee: catering_hamburger)
    product_fee(annual, wine, amount_cents: 5_000)
    product_fee(annual, salad, amount_cents: 10_000, product_filter: caprese)
    product_fee(annual, salad, amount_cents: 14_000, product_filter: caesar)
    product_fee(annual, hamburger, amount_cents: 3_001)
  end

  def product_fee(contract, product, amount_cents:, product_filter: nil, true_up_parent_fee: nil, fee_invoice: invoice, from_datetime: "2026-10-01T00:00:00Z", **attributes)
    rate_card = create(:rate_card, organization:, product:, product_filter:)
    contract_rate_card = create(:contract_rate_card, organization:, contract:, rate_card:)

    create(
      :fee,
      **attributes,
      invoice: fee_invoice,
      organization: fee_invoice.organization,
      subscription: nil,
      fee_type: "product",
      invoiceable_type: "Product",
      invoiceable_id: product.id,
      contract:,
      contract_rate_card:,
      rate_card_rate: create(:rate_card_rate, organization:, rate_card:),
      product_filter: true_up_parent_fee ? nil : product_filter,
      true_up_parent_fee:,
      amount_cents:,
      properties: {"from_datetime" => from_datetime, "to_datetime" => "2026-10-31T23:59:59Z"}
    )
  end

  def amounts
    result.fees.map(&:amount_cents)
  end

  def fee_groups
    result.fees.map { [it.contract_id, it.invoiceable_id, (it.true_up_parent_fee || it).product_filter_id] }.uniq
  end

  # The same groups in the order of the tree that draws the headers; a product's own row comes before its filters.
  def tree_groups
    Invoices::ProductCatalogTreeService.call(invoice:).contracts.flat_map do |group|
      group.sections.flat_map(&:products).flat_map do |product_group|
        [[group.contract.id, product_group.product.id, nil]] +
          product_group.filters.map { [group.contract.id, product_group.product.id, it.filter.id] }
      end
    end
  end

  it "orders the fees by contract, category, product, filter and period" do
    expect(amounts).to eq([
      3_001, # annual > food > hamburger
      14_000, # annual > food > salad > caesar
      10_000, # annual > food > salad > caprese
      5_000, # annual > standalone > wine
      6_000, # catering > food > hamburger
      3_000, # catering > food > hamburger, true-up right after its parent
      6_001 # catering > food > salad
    ])
  end

  context "with a blank invoice display name" do
    let(:salad) { create(:product, organization:, product_category: food, name: "Salad", code: "salad", invoice_display_name: " ") }

    it "sorts on the name, as the PDF does" do
      expect(amounts).to eq([3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end
  end

  context "with a display name that starts with a space" do
    let(:zucchini) { create(:product, organization:, product_category: food, name: "Zucchini", code: "zucchini", invoice_display_name: " Zucchini") }

    before { product_fee(annual, zucchini, amount_cents: 7) }

    it "keeps the space when sorting, as the PDF and the tree do" do
      expect(amounts).to eq([7, 3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end

    it "lists the groups in the order of the product catalog tree" do
      expect(fee_groups).to eq(tree_groups & fee_groups)
    end
  end

  it "lists the groups in the order of the product catalog tree" do
    expect(fee_groups).to eq(tree_groups & fee_groups)
  end

  context "with two periods in one product" do
    # The highest id puts the earlier period last if the query sorted on ids alone.
    before { product_fee(annual, hamburger, amount_cents: 9, from_datetime: "2026-09-01T00:00:00Z", id: "ffffffff-ffff-4fff-bfff-ffffffffffff") }

    it "lists the earlier period first" do
      expect(amounts).to eq([9, 3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end
  end

  context "with a name in lower case" do
    let(:apple) { create(:product, organization:, product_category: food, name: "apple", code: "apple", invoice_display_name: nil) }

    before { product_fee(annual, apple, amount_cents: 8) }

    it "sorts it regardless of case, as the PDF and the tree do" do
      expect(amounts).to eq([8, 3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end

    it "lists the groups in the order of the product catalog tree" do
      expect(fee_groups).to eq(tree_groups & fee_groups)
    end
  end

  context "with a second category that sorts before Food, whose product sorts after Food's" do
    let(:drinks) { create(:product_category, organization:, name: "Drinks", invoice_display_name: nil) }
    let(:zinfandel) { create(:product, organization:, product_category: drinks, name: "Zinfandel", code: "zinfandel", invoice_display_name: nil) }

    before { product_fee(annual, zinfandel, amount_cents: 11) }

    it "sorts the categories by name" do
      expect(amounts).to eq([11, 3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end

    it "lists the groups in the order of the product catalog tree" do
      expect(fee_groups).to eq(tree_groups & fee_groups)
    end
  end

  context "with an unfiltered fee next to filtered fees of the same product" do
    before { product_fee(annual, salad, amount_cents: 12) }

    it "lists the product's own row before its filters" do
      expect(amounts).to eq([3_001, 12, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end

    it "lists the groups in the order of the product catalog tree" do
      expect(fee_groups).to eq(tree_groups & fee_groups)
    end
  end

  context "with a contract without a name, on a plan" do
    let(:brunch) { create(:catalog_plan, organization:, name: "Bistro brunch", invoice_display_name: nil) }

    before { product_fee(create(:contract, organization:, customer:, name: nil, catalog_plan: brunch), wine, amount_cents: 13) }

    it "sorts it on the plan name" do
      expect(amounts).to eq([3_001, 14_000, 10_000, 5_000, 13, 6_000, 3_000, 6_001])
    end

    it "lists the groups in the order of the product catalog tree" do
      expect(fee_groups).to eq(tree_groups & fee_groups)
    end
  end

  context "with contracts without a name or a plan" do
    # The lower id goes to Z-100, so an order on ids alone would list it first.
    let(:z_contract) { create(:contract, organization:, customer:, name: nil, catalog_plan: nil, code: "Z-100", id: "00000000-0000-4000-8000-000000000001") }
    let(:a_contract) { create(:contract, organization:, customer:, name: nil, catalog_plan: nil, code: "A-200", id: "ffffffff-ffff-4fff-bfff-fffffffffffe") }

    before do
      product_fee(z_contract, wine, amount_cents: 1)
      product_fee(a_contract, wine, amount_cents: 2)
    end

    it "sorts them on their code, as the PDF does" do
      expect(amounts).to eq([2, 3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001, 1])
    end

    it "lists the groups in the order of the product catalog tree" do
      expect(fee_groups).to eq(tree_groups & fee_groups)
    end
  end

  context "with fees of another invoice and of another type" do
    before do
      product_fee(annual, wine, amount_cents: 1, fee_invoice: create(:invoice, organization:, customer:))
      create(:fee, invoice:, organization:, amount_cents: 2)
    end

    it "leaves them out" do
      expect(amounts).to eq([3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end
  end

  context "when the invoice is still generating" do
    let(:filters) { {invoice_id: create(:invoice, organization:, customer:, status: :generating).id} }

    it "fails with a not found error" do
      expect(result).to be_failure
      expect(result.error.error_code).to eq("invoice_not_found")
    end
  end

  context "when the invoice belongs to another organization" do
    let(:filters) { {invoice_id: create(:invoice).id} }

    it "fails with a not found error" do
      expect(result).to be_failure
      expect(result.error.error_code).to eq("invoice_not_found")
    end
  end

  context "with a contract filter" do
    let(:filters) { {invoice_id: invoice.id, contract_id: catering.id} }

    it "returns the fees of that contract" do
      expect(amounts).to eq([6_000, 3_000, 6_001])
    end
  end

  context "with a product categories filter" do
    let(:filters) { {invoice_id: invoice.id, product_category_ids: [food.id]} }

    it "leaves out the standalone products" do
      expect(amounts).to eq([3_001, 14_000, 10_000, 6_000, 3_000, 6_001])
    end

    context "with the products without a category" do
      let(:filters) { {invoice_id: invoice.id, product_category_ids: [food.id], without_product_category: true} }

      it "returns the union of both" do
        expect(amounts).to eq([3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
      end
    end
  end

  context "with the products without a category alone" do
    let(:filters) { {invoice_id: invoice.id, without_product_category: true} }

    it "returns the fees of products without a category" do
      expect(amounts).to eq([5_000])
    end
  end

  context "with a products filter" do
    let(:filters) { {invoice_id: invoice.id, product_ids: [salad.id]} }

    it "returns the fees of those products" do
      expect(amounts).to eq([14_000, 10_000, 6_001])
    end
  end

  context "with a product filters filter" do
    let(:filters) { {invoice_id: invoice.id, product_filter_ids: [caesar.id]} }

    it "returns the fees of those filters" do
      expect(amounts).to eq([14_000])
    end

    context "with a true-up on a filtered fee" do
      before { product_fee(annual, salad, amount_cents: 200, true_up_parent_fee: invoice.fees.find_by(amount_cents: 14_000)) }

      it "keeps the true-up with the filter of the fee it tops up" do
        expect(amounts).to eq([14_000, 200])
      end
    end

    context "with the fees without a filter" do
      let(:filters) { {invoice_id: invoice.id, product_filter_ids: [caesar.id], without_product_filter: true} }

      it "returns the union of both" do
        expect(amounts).to eq([3_001, 14_000, 5_000, 6_000, 3_000, 6_001])
      end
    end
  end

  context "with the fees without a filter alone" do
    let(:filters) { {invoice_id: invoice.id, without_product_filter: true} }

    it "returns the unfiltered fees, true-ups of unfiltered fees included" do
      expect(amounts).to eq([3_001, 5_000, 6_000, 3_000, 6_001])
    end
  end

  context "with a product type filter" do
    let(:filters) { {invoice_id: invoice.id, product_type: "fixed"} }

    it "returns the fees of products of that type" do
      expect(amounts).to eq([5_000])
    end

    context "when the product type is unknown" do
      let(:filters) { {invoice_id: invoice.id, product_type: "bogus"} }

      it "fails with the product types allowed" do
        expect(result).to be_failure
        expect(result.error.messages).to eq(product_type: ["value_is_invalid"])
        expect(result.error.meta).to eq(product_type: {allowed_values: %w[metered fixed]})
      end
    end
  end

  context "with a malformed id" do
    let(:filters) { {invoice_id: invoice.id, product_ids: ["not-a-uuid"]} }

    it "matches nothing" do
      expect(amounts).to eq([])
    end
  end

  context "with empty id lists" do
    let(:filters) { {invoice_id: invoice.id, contract_id: "", product_category_ids: [], product_ids: [], product_filter_ids: []} }

    it "does not filter" do
      expect(amounts).to eq([3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end
  end

  context "with a search term matching a product" do
    let(:search_term) { "HAMB" }

    it "returns the fees of that product, true-ups included" do
      expect(amounts).to eq([3_001, 6_000, 3_000])
    end
  end

  context "with a search term matching a filter" do
    let(:search_term) { "caes" }

    it "returns the whole product in the contracts where the filter matched, so the rows add up to the product header" do
      expect(amounts).to eq([14_000, 10_000])
    end
  end

  context "with a discarded product" do
    before { wine.discard! }

    it "still returns its fees, in place" do
      expect(amounts).to eq([3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end
  end

  context "with a discarded category and filter" do
    before do
      food.discard!
      caesar.discard!
    end

    it "still returns their fees, in place" do
      expect(amounts).to eq([3_001, 14_000, 10_000, 5_000, 6_000, 3_000, 6_001])
    end
  end

  context "with pagination" do
    let(:pagination) { {page: 2, limit: 2} }

    it "returns the requested page" do
      expect(amounts).to eq([10_000, 5_000])
      expect(result.fees.total_count).to eq(7)
    end

    context "when the limit is above the maximum" do
      let(:pagination) { {page: 1, limit: 500} }

      it "caps it" do
        expect(result.fees.limit_value).to eq(described_class::MAX_LIMIT)
      end
    end
  end
end
