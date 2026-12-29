# frozen_string_literal: true

require "rails_helper"

RSpec.describe RateCard do
  subject(:rate_card) { build(:rate_card) }

  it_behaves_like "paper_trail traceable"

  it_behaves_like "a catalog code", :rate_card

  it { expect(described_class).to be_soft_deletable }

  describe "enums" do
    it do
      expect(rate_card).to define_enum_for(:billing_timing)
        .backed_by_column_of_type(:enum)
        .validating
        .with_values(arrears: "arrears", advance: "advance")

      expect(rate_card).to define_enum_for(:regroup_paid_fees)
        .backed_by_column_of_type(:enum)
        .validating(allowing_nil: true)
        .with_values(invoice: "invoice")
        .with_prefix(:regroup_paid_fees)
      expect(rate_card.regroup_paid_fees).to be_nil
    end
  end

  describe "associations" do
    it do
      expect(rate_card).to belong_to(:organization)
      expect(rate_card).to belong_to(:product)
      expect(rate_card).to belong_to(:product_filter).optional
      expect(rate_card).to have_many(:rates).class_name("RateCardRate").inverse_of(:rate_card)
      expect(rate_card).to have_many(:plan_applied_rate_cards).class_name("PlanRateCard")
      expect(rate_card).to have_many(:contract_applied_rate_cards).class_name("ContractRateCard")
      expect(rate_card).to have_many(:applied_taxes).class_name("RateCard::AppliedTax").dependent(:destroy)
      expect(rate_card).to have_many(:taxes).through(:applied_taxes)
    end
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:name) }
    it { is_expected.to validate_presence_of(:code) }

    describe "filter scoping" do
      it "rejects a filter belonging to another product" do
        organization = create(:organization)
        foreign_filter = create(:product_filter, organization:)
        rate_card = build(:rate_card, organization:, product_filter: foreign_filter)
        rate_card.valid?

        expect(rate_card.errors.where(:product_filter, :does_not_belong_to_product)).to be_present
      end

      it "accepts a filter of the card's own item" do
        filter = create(:product_filter)
        rate_card = build(:rate_card, organization: filter.organization, product: filter.product, product_filter: filter)

        expect(rate_card).to be_valid
      end
    end

    describe "display_on_invoice compatibility" do
      it "rejects hiding fees on an arrears card" do
        hidden = build(:rate_card, billing_timing: "arrears", display_on_invoice: false)
        hidden.valid?
        expect(hidden.errors.where(:display_on_invoice).map(&:type)).to eq([:not_allowed_for_billing_timing])
      end

      it "accepts hiding fees on an advance card" do
        expect(build(:rate_card, billing_timing: "advance", display_on_invoice: false)).to be_valid
      end

      it "accepts a displayed arrears card" do
        expect(build(:rate_card, billing_timing: "arrears", display_on_invoice: true)).to be_valid
      end

      context "with a fixed product" do
        let(:product) { build(:product, :fixed) }

        it "rejects hiding fees on both timings, reporting the product type" do
          %w[advance arrears].each do |timing|
            card = build(:rate_card, product:, organization: product.organization, billing_timing: timing, display_on_invoice: false)
            card.valid?
            expect(card.errors.where(:display_on_invoice).map(&:type)).to eq([:not_allowed_for_product_type])
          end
        end

        it "accepts a displayed card on either timing" do
          %w[advance arrears].each do |timing|
            expect(build(:rate_card, product:, organization: product.organization, billing_timing: timing, display_on_invoice: true)).to be_valid
          end
        end
      end
    end

    describe "proration compatibility" do
      it "rejects proration on a metered metric" do
        metered = create(:product, billable_metric: create(:billable_metric, recurring: false))
        card = build(:rate_card, organization: metered.organization, product: metered, proration: true)
        card.valid?
        expect(card.errors.where(:proration).map(&:type)).to eq([:requires_recurring_metric])
      end

      it "rejects proration on a weighted_sum metric" do
        metric = create(:billable_metric, aggregation_type: "weighted_sum_agg", recurring: true, field_name: "value", weighted_interval: "seconds")
        product = create(:product, organization: metric.organization, billable_metric: metric)
        card = build(:rate_card, organization: product.organization, product:, proration: true)
        card.valid?
        expect(card.errors.where(:proration).map(&:type)).to eq([:not_allowed_for_aggregation_type])
      end

      it "accepts proration on a recurring metric" do
        metric = create(:billable_metric, aggregation_type: "sum_agg", recurring: true, field_name: "amount")
        product = create(:product, organization: metric.organization, billable_metric: metric)

        expect(build(:rate_card, organization: product.organization, product:, proration: true)).to be_valid
      end

      it "accepts proration on a fixed product" do
        product = create(:product, :fixed, :standalone)

        expect(build(:rate_card, organization: product.organization, product:, proration: true)).to be_valid
      end
    end

    describe "regroup_paid_fees compatibility" do
      it "names the field that actually conflicts" do
        arrears = build(:rate_card, regroup_paid_fees: "invoice", billing_timing: "arrears", display_on_invoice: false)
        arrears.valid?
        expect(arrears.errors.where(:regroup_paid_fees).map(&:type)).to eq([:not_allowed_for_billing_timing])

        displayed = build(:rate_card, regroup_paid_fees: "invoice", billing_timing: "advance", display_on_invoice: true)
        displayed.valid?
        expect(displayed.errors.where(:regroup_paid_fees).map(&:type)).to eq([:not_allowed_with_display_on_invoice])

        both = build(:rate_card, regroup_paid_fees: "invoice", billing_timing: "arrears", display_on_invoice: true)
        both.valid?
        expect(both.errors.where(:regroup_paid_fees).map(&:type))
          .to match_array(%i[not_allowed_for_billing_timing not_allowed_with_display_on_invoice])

        valid = build(:rate_card, regroup_paid_fees: "invoice", billing_timing: "advance", display_on_invoice: false)
        expect(valid).to be_valid
      end

      it "reports only the inclusion failure for an invalid value, not the pairing rule" do
        card = build(:rate_card, regroup_paid_fees: "bogus", billing_timing: "advance", display_on_invoice: true)
        card.valid?
        expect(card.errors.where(:regroup_paid_fees).map(&:type)).to eq([:inclusion])
      end
    end

    describe "currency inclusion" do
      it "is valid with an accepted currency" do
        expect(build(:rate_card, currency: "USD")).to be_valid
      end

      it "is invalid with an unknown currency" do
        rate_card = build(:rate_card, currency: "ABC")
        rate_card.valid?
        expect(rate_card.errors.where(:currency, :inclusion)).to be_present
        expect(rate_card.errors.where(:currency, :blank)).to be_empty
      end

      it "reports only the presence error when the currency is missing" do
        rate_card = build(:rate_card, currency: nil)
        rate_card.valid?
        expect(rate_card.errors.where(:currency, :blank)).to be_present
        expect(rate_card.errors.where(:currency, :inclusion)).to be_empty
      end
    end

    describe "code uniqueness per organization" do
      it "rejects a duplicate code within the same organization, even on a different product" do
        existing = create(:rate_card)
        duplicate = build(:rate_card, organization: existing.organization, code: existing.code)
        duplicate.valid?
        expect(duplicate.errors.where(:code, :taken)).to be_present
      end

      it "allows the same code in a different organization" do
        existing = create(:rate_card)
        other = build(:rate_card, code: existing.code)
        other.valid?
        expect(other.errors.where(:code, :taken)).not_to be_present
      end
    end
  end

  describe "#attached_to_plan_or_subscription?" do
    let(:rate_card) { create(:rate_card) }

    it "is false when no plan or subscription references the card" do
      expect(rate_card.attached_to_plan_or_subscription?).to be(false)
    end

    it "is true when a plan references the card" do
      create(:plan_rate_card, organization: rate_card.organization, rate_card:)

      expect(rate_card.attached_to_plan_or_subscription?).to be(true)
    end

    it "is true when a subscription references the card" do
      create(:contract_rate_card, organization: rate_card.organization, rate_card:)

      expect(rate_card.attached_to_plan_or_subscription?).to be(true)
    end
  end

  describe "#attached_to_subscriptions?" do
    subject(:rate_card) { create(:rate_card) }

    it "is false without any subscription linkage" do
      expect(rate_card.attached_to_subscriptions?).to be(false)
    end

    it "is false when on a catalog plan without contracts" do
      create(:plan_rate_card, organization: rate_card.organization, rate_card:)

      expect(rate_card.attached_to_subscriptions?).to be(false)
    end

    it "is true when on a catalog plan that has contracts" do
      catalog_plan = create(:catalog_plan, organization: rate_card.organization)
      create(:plan_rate_card, organization: rate_card.organization, catalog_plan:, rate_card:)
      create(:contract, catalog_plan:, organization: rate_card.organization)

      expect(rate_card.attached_to_subscriptions?).to be(true)
    end

    it "is true when attached directly to a contract" do
      create(:contract_rate_card, organization: rate_card.organization, rate_card:)

      expect(rate_card.attached_to_subscriptions?).to be(true)
    end

    it "is false when the contracts of its plan don't follow it, as their own cards bill them" do
      catalog_plan = create(:catalog_plan, organization: rate_card.organization)
      create(:plan_rate_card, organization: rate_card.organization, catalog_plan:, rate_card:)
      create(:contract, catalog_plan:, organization: rate_card.organization, sync_from_plan: false)

      expect(rate_card.attached_to_subscriptions?).to be(false)
    end

    context "when its only contracts are canceled" do
      before do
        catalog_plan = create(:catalog_plan, organization: rate_card.organization)
        create(:plan_rate_card, organization: rate_card.organization, catalog_plan:, rate_card:)
        customer = create(:customer, organization: rate_card.organization)
        contract = create(:contract, :canceled, catalog_plan:, organization: rate_card.organization, customer:)
        create(:contract_rate_card, organization: rate_card.organization, contract:, rate_card:)
      end

      it "is false, as a canceled contract never took effect" do
        expect(rate_card.attached_to_subscriptions?).to be(false)
      end
    end

    %i[draft pending terminated].each do |status|
      context "when on a plan with a #{status} contract" do
        before do
          catalog_plan = create(:catalog_plan, organization: rate_card.organization)
          create(:plan_rate_card, organization: rate_card.organization, catalog_plan:, rate_card:)
          customer = create(:customer, organization: rate_card.organization)
          create(:contract, status, catalog_plan:, organization: rate_card.organization, customer:)
        end

        it "is true" do
          expect(rate_card.attached_to_subscriptions?).to be(true)
        end
      end

      context "when attached directly to a #{status} contract" do
        before do
          customer = create(:customer, organization: rate_card.organization)
          contract = create(:contract, status, organization: rate_card.organization, customer:)
          create(:contract_rate_card, organization: rate_card.organization, contract:, rate_card:)
        end

        it "is true" do
          expect(rate_card.attached_to_subscriptions?).to be(true)
        end
      end
    end
  end

  describe "#in_product_scope?" do
    subject(:covered) { cards.map { it.in_product_scope?(product_id:, product_filter_id:, with_product_filters:) } }

    let_it_be(:product) { create(:product) }
    let_it_be(:eu) { create(:product_filter, organization: product.organization, product:) }
    let_it_be(:us) { create(:product_filter, organization: product.organization, product:) }

    let(:base_card) { build_stubbed(:rate_card, product:) }
    let(:eu_card) { build_stubbed(:rate_card, product:, product_filter: eu) }
    let(:us_card) { build_stubbed(:rate_card, product:, product_filter: us) }
    let(:other_card) { build_stubbed(:rate_card) }
    let(:cards) { [base_card, eu_card, us_card, other_card] }

    context "with a product scope" do
      let(:product_id) { product.id }
      let(:product_filter_id) { nil }
      let(:with_product_filters) { false }

      it "covers the product's unfiltered card only" do
        expect(covered).to eq([true, false, false, false])
      end

      context "with product filters" do
        let(:with_product_filters) { true }

        it "covers every card of the product" do
          expect(covered).to eq([true, true, true, false])
        end
      end
    end

    context "with a filter scope" do
      let(:product_id) { product.id }
      let(:product_filter_id) { eu.id }
      let(:with_product_filters) { false }

      it "covers that filter's card only" do
        expect(covered).to eq([false, true, false, false])
      end

      context "without a product" do
        let(:product_id) { nil }

        it "covers that filter's card only" do
          expect(covered).to eq([false, true, false, false])
        end
      end

      context "with another product" do
        let(:product_id) { other_card.product_id }

        it "covers no card" do
          expect(covered).to eq([false, false, false, false])
        end
      end
    end
  end
end
