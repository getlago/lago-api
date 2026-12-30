# frozen_string_literal: true

require "rails_helper"

describe CatalogWalletSelectors::ReplaceService do
  subject(:result) { described_class.call(wallet:, scope:) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:product) { create(:product, organization:, code: "api_calls") }
  let_it_be(:product_filter) { create(:product_filter, organization:, product:, code: "premium_model") }

  let(:wallet) { create(:plan_wallet, organization:) }
  let(:scope) do
    [
      {type: "contract", fee_types: ["metered"]},
      {type: "contract", product_code: "api_calls", with_product_filters: true},
      {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
    ]
  end

  def targets(selectors)
    selectors.map do |selector|
      selector.attributes.symbolize_keys
        .slice(:selector_type, :fee_type, :product_id, :product_filter_id, :with_product_filters)
        .compact
    end
  end

  it "stores one selector per target on the wallet" do
    expect(result).to be_success
    expect(result.scope_changed).to be(true)
    expect(targets(result.selectors)).to match_array([
      {selector_type: "fee_type", fee_type: "metered", with_product_filters: false},
      {selector_type: "product", product_id: product.id, with_product_filters: true},
      {selector_type: "product_filters", product_filter_id: product_filter.id, with_product_filters: false}
    ])
    expect(result.selectors.map { [it.organization_id, it.plan_wallet_id, it.catalog_wallet_id] }.uniq)
      .to eq([[organization.id, wallet.id, nil]])
  end

  context "with several entries of one kind" do
    let(:scope) do
      [
        {type: "contract", product_code: "api_calls"},
        {type: "contract", product_code: "storage"},
        {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]},
        {type: "contract", product_code: "storage", product_filter_codes: ["region"]}
      ]
    end

    before do
      storage = create(:product, organization:, code: "storage")
      create(:product_filter, organization:, product: storage, code: "region")
    end

    it "looks each kind up in one query" do
      lookups = Hash.new(0)
      counter = lambda do |_name, _start, _finish, _id, payload|
        table = payload[:sql][/SELECT .* FROM "(products|product_filters)"/, 1]
        lookups[table] += 1 if table
      end

      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { result }

      expect(result).to be_success
      expect(result.selectors.count).to eq(4)
      expect(lookups).to eq({"products" => 1, "product_filters" => 1})
    end
  end

  context "when the wallet belongs to a contract" do
    let(:wallet) { create(:catalog_wallet, organization:) }
    let(:scope) { [{type: "contract", fee_types: ["fixed"]}] }

    it "stores the selector on the contract wallet" do
      expect(result).to be_success
      expect(result.selectors.sole).to have_attributes(catalog_wallet_id: wallet.id, plan_wallet_id: nil, fee_type: "fixed")
    end
  end

  context "when the wallet does not exist" do
    let(:wallet) { nil }

    it "returns a not found failure" do
      expect(result).not_to be_success
      expect(result.error.resource).to eq("wallet")
    end
  end

  context "when a product entry omits the filters flag" do
    let(:scope) { [{type: "contract", product_code: "api_calls"}] }

    it "leaves the product's filters out" do
      expect(result.selectors.sole.with_product_filters).to be(false)
    end
  end

  context "when two entries name the same product" do
    let(:scope) do
      [
        {type: "contract", product_code: "api_calls"},
        {type: "contract", product_code: "api_calls", with_product_filters: true}
      ]
    end

    it "stores it once, with its filters" do
      expect(targets(result.selectors)).to eq([{selector_type: "product", product_id: product.id, with_product_filters: true}])
    end
  end

  context "when two entries name the same filter" do
    let(:scope) do
      [
        {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]},
        {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
      ]
    end

    it "stores it once" do
      expect(targets(result.selectors))
        .to eq([{selector_type: "product_filters", product_filter_id: product_filter.id, with_product_filters: false}])
    end
  end

  context "when two products have a filter with the same code" do
    let(:storage) { create(:product, organization:, code: "storage") }
    let(:storage_filter) { create(:product_filter, organization:, product: storage, code: "premium_model") }
    let(:scope) do
      [
        {type: "contract", product_code: "storage", product_filter_codes: ["premium_model"]},
        {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
      ]
    end

    before { storage_filter }

    it "stores each product's own filter" do
      expect(result).to be_success
      expect(wallet.selectors.reload.map(&:product_filter_id)).to contain_exactly(storage_filter.id, product_filter.id)
      expect(wallet.selectors.map { [it.product_filter.product_id, it.product_filter_id] })
        .to contain_exactly([storage.id, storage_filter.id], [product.id, product_filter.id])
    end
  end

  context "when two entries name the same fee type" do
    let(:scope) { [{type: "contract", fee_types: ["fixed"]}, {type: "contract", fee_types: %w[fixed metered]}] }

    it "stores it once" do
      expect(targets(result.selectors)).to match_array([
        {selector_type: "fee_type", fee_type: "fixed", with_product_filters: false},
        {selector_type: "fee_type", fee_type: "metered", with_product_filters: false}
      ])
    end
  end

  context "when a product and one of its filters are both named" do
    let(:scope) do
      [
        {type: "contract", product_code: "api_calls", with_product_filters: false},
        {type: "contract", product_code: "api_calls", product_filter_codes: ["premium_model"]}
      ]
    end

    it "keeps both targets" do
      expect(targets(result.selectors)).to match_array([
        {selector_type: "product", product_id: product.id, with_product_filters: false},
        {selector_type: "product_filters", product_filter_id: product_filter.id, with_product_filters: false}
      ])
    end
  end

  context "when the wallet already has selectors" do
    let(:scope) { [{type: "contract", fee_types: ["metered"]}, {type: "contract", product_code: "api_calls"}] }
    let(:kept_selector) { create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: wallet) }
    let(:changed_selector) do
      create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: wallet,
        selector_type: "product", fee_type: nil, product:, with_product_filters: true)
    end
    let(:removed_selector) do
      create(:catalog_wallet_selector, :plan_level, organization:, plan_wallet: wallet,
        fee_type: "fixed")
    end

    before do
      kept_selector
      changed_selector
      removed_selector
    end

    it "keeps the matching ones, updates their flag and removes the others" do
      expect(result).to be_success
      expect(result.scope_changed).to be(true)
      expect(result.selectors.map(&:id)).to match_array([kept_selector.id, changed_selector.id])
      expect(changed_selector.reload.with_product_filters).to be(false)
      expect(CatalogWalletSelector.where(id: removed_selector.id)).to be_empty
    end

    it "ignores a reordering of the saved scope" do
      result
      expect(described_class.call!(wallet:, scope: scope.reverse).scope_changed).to be(false)
    end

    context "when the scope is empty" do
      let(:scope) { [] }

      it "removes every selector" do
        expect(result).to be_success
        expect(wallet.selectors.reload).to be_empty
      end
    end

    context "when an entry is refused" do
      let(:scope) { [{type: "contract", fee_types: ["fixed"]}, {type: "contract", product_code: "unknown"}] }

      it "leaves the selectors as they were" do
        expect(result).not_to be_success
        expect(wallet.selectors.reload.map(&:id)).to match_array([kept_selector.id, changed_selector.id, removed_selector.id])
      end
    end
  end

  context "when the scope has another shape" do
    let(:scope) { {} }

    it "returns the validation failure and stores nothing" do
      expect(result).not_to be_success
      expect(result.error.messages).to eq({scope: ["value_is_invalid"]})
      expect(wallet.selectors.reload).to be_empty
    end
  end

  describe "refused entries" do
    before do
      storage = create(:product, organization:, code: "storage")
      create(:product_filter, organization:, product: storage, code: "region")
    end

    [
      ["an unknown product", {type: "contract", product_code: "unknown"}, :product_code, "product_not_found"],
      ["filters of an unknown product", {type: "contract", product_code: "unknown", product_filter_codes: ["premium_model"]}, :product_code, "product_not_found"],
      ["an unknown product filter", {type: "contract", product_code: "api_calls", product_filter_codes: ["unknown"]}, :product_filter_codes, "product_filter_not_found"],
      ["a filter of another product", {type: "contract", product_code: "api_calls", product_filter_codes: ["region"]}, :product_filter_codes, "product_filter_not_found"]
    ].each do |description, entry, field, error_code|
      context "with #{description}" do
        let(:scope) { [{type: "contract", fee_types: ["metered"]}, entry] }

        it "fails on that entry's #{field} and stores nothing" do
          expect(result).not_to be_success
          expect(result.error.messages).to eq({"scope[1].#{field}": [error_code]})
          expect(wallet.selectors.reload).to be_empty
        end
      end
    end

    context "with a product of another organization" do
      let(:scope) { [{type: "contract", product_code: create(:product, organization: create(:organization)).code}] }

      it "does not find it" do
        expect(result.error.messages).to eq({"scope[0].product_code": ["product_not_found"]})
      end
    end
  end
end
