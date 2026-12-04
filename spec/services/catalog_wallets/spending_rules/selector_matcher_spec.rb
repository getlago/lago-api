# frozen_string_literal: true

require "rails_helper"

describe CatalogWallets::SpendingRules::SelectorMatcher do
  subject(:match) { described_class.match?(selectors, fee) }

  let_it_be(:organization) { create(:organization) }
  let_it_be(:category) { create(:product_category, organization:) }
  let_it_be(:api_calls) { create(:product, organization:, product_category: category) }
  let_it_be(:eu) { create(:product_filter, organization:, product: api_calls) }
  let_it_be(:us) { create(:product_filter, organization:, product: api_calls) }
  let_it_be(:storage) { create(:product, organization:) }
  let_it_be(:seats) { create(:product, :fixed, :standalone, organization:) }
  let_it_be(:api_calls_card) { create(:rate_card, organization:, product: api_calls) }
  let_it_be(:eu_card) { create(:rate_card, organization:, product: api_calls, product_filter: eu) }
  let_it_be(:us_card) { create(:rate_card, organization:, product: api_calls, product_filter: us) }
  let_it_be(:storage_card) { create(:rate_card, organization:, product: storage) }
  let_it_be(:seats_card) { create(:rate_card, organization:, product: seats) }

  let(:rate_card) { api_calls_card }
  let(:contract_rate_card) { build_stubbed(:contract_rate_card, organization:, rate_card:) }
  let(:fee_filter) { rate_card.product_filter }
  let(:true_up_parent_fee) { nil }
  let(:fee) do
    build(
      :fee,
      organization:,
      invoice: nil,
      subscription: nil,
      fee_type: :product,
      invoiceable: nil,
      product_filter: fee_filter,
      contract_rate_card:,
      true_up_parent_fee:
    )
  end

  context "without selector" do
    let(:selectors) { [] }
    let(:rate_card) { seats_card }

    it { is_expected.to be(true) }
  end

  context "with a fee_type selector" do
    let(:selectors) { [build(:catalog_wallet_selector, organization:, selector_type: "fee_type", fee_type: "metered")] }

    it "matches a fee of a product of that type" do
      expect(match).to be(true)
    end

    context "when the product is of the other type" do
      let(:rate_card) { seats_card }

      it { is_expected.to be(false) }
    end

    context "when the product is discarded" do
      let(:rate_card) { build_stubbed(:rate_card, organization:, product: create(:product, organization:, deleted_at: Time.current)) }

      it "reads the product's current type" do
        expect(match).to be(true)
      end
    end
  end

  context "with a product_category selector" do
    let(:selectors) do
      [build(:catalog_wallet_selector, organization:, selector_type: "product_category", fee_type: nil, product_category: category)]
    end

    it "matches a fee of a product in that category" do
      expect(match).to be(true)
    end

    context "when the product is in another category" do
      let(:rate_card) { storage_card }

      it { is_expected.to be(false) }
    end

    context "when the product has no category" do
      let(:rate_card) { seats_card }

      it { is_expected.to be(false) }
    end
  end

  context "with a product selector" do
    let(:with_product_filters) { false }
    let(:selectors) do
      [build(:catalog_wallet_selector, organization:, selector_type: "product", fee_type: nil, product: api_calls, with_product_filters:)]
    end

    it "matches the fee of the product's unfiltered card" do
      expect(match).to be(true)
    end

    context "when the fee is of a filtered card" do
      let(:rate_card) { eu_card }

      it { is_expected.to be(false) }
    end

    context "when the fee is a true-up of the EU card" do
      let(:rate_card) { eu_card }
      let(:fee_filter) { nil }
      let(:true_up_parent_fee) do
        build(:fee, organization:, invoice: nil, subscription: nil, fee_type: :product, invoiceable: api_calls, product_filter: eu, contract_rate_card:)
      end

      it { is_expected.to be(false) }
    end

    context "when the fee is another product's" do
      let(:rate_card) { storage_card }

      it { is_expected.to be(false) }
    end

    context "with product filters" do
      let(:with_product_filters) { true }

      it "matches the fee of the product's unfiltered card" do
        expect(match).to be(true)
      end

      context "when the fee is of the EU card" do
        let(:rate_card) { eu_card }

        it { is_expected.to be(true) }
      end

      context "when the fee is of the US card" do
        let(:rate_card) { us_card }

        it { is_expected.to be(true) }
      end

      context "when the fee is a true-up of the EU card" do
        let(:rate_card) { eu_card }
        let(:fee_filter) { nil }
        let(:true_up_parent_fee) do
          build(:fee, organization:, invoice: nil, subscription: nil, fee_type: :product, invoiceable: api_calls, product_filter: eu, contract_rate_card:)
        end

        it { is_expected.to be(true) }
      end

      context "when the fee is another product's" do
        let(:rate_card) { storage_card }

        it { is_expected.to be(false) }
      end
    end
  end

  context "with a product_filters selector" do
    let(:selectors) do
      [build(:catalog_wallet_selector, organization:, selector_type: "product_filters", fee_type: nil, product_filter: eu)]
    end

    it "refuses the fee of the product's unfiltered card" do
      expect(match).to be(false)
    end

    context "when the fee is of that filter's card" do
      let(:rate_card) { eu_card }

      it { is_expected.to be(true) }
    end

    context "when the fee is a true-up of the EU card" do
      let(:rate_card) { eu_card }
      let(:fee_filter) { nil }
      let(:true_up_parent_fee) do
        build(:fee, organization:, invoice: nil, subscription: nil, fee_type: :product, invoiceable: api_calls, product_filter: eu, contract_rate_card:)
      end

      it { is_expected.to be(true) }
    end

    context "when the fee is of another filter's card" do
      let(:rate_card) { us_card }

      it { is_expected.to be(false) }
    end
  end

  context "with several selectors" do
    let(:selectors) do
      [
        build(:catalog_wallet_selector, organization:, selector_type: "fee_type", fee_type: "fixed"),
        build(:catalog_wallet_selector, organization:, selector_type: "product_filters", fee_type: nil, product_filter: us),
        build(:catalog_wallet_selector, organization:, selector_type: "product", fee_type: nil, product: api_calls)
      ]
    end

    it "matches when one selector matches" do
      expect(match).to be(true)
    end

    context "when no selector matches" do
      let(:rate_card) { eu_card }

      it { is_expected.to be(false) }
    end
  end
end
