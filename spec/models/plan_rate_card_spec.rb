# frozen_string_literal: true

require "rails_helper"

RSpec.describe PlanRateCard do
  subject(:plan_rate_card) { build(:plan_rate_card) }

  it_behaves_like "paper_trail traceable"

  it { expect(described_class).to be_soft_deletable }

  describe "enums" do
    it do
      expect(plan_rate_card).to define_enum_for(:billing_scope)
        .backed_by_column_of_type(:enum)
        .with_values(cycle: "cycle", segment: "segment")
        .with_default(:cycle)
        .with_prefix
        .validating
    end
  end

  describe "associations" do
    it do
      expect(plan_rate_card).to belong_to(:organization)
      expect(plan_rate_card).to belong_to(:catalog_plan)
      expect(plan_rate_card).to belong_to(:rate_card)
      expect(plan_rate_card).to have_many(:rate_phases).order(:position)
      expect(plan_rate_card).to have_one(:product).through(:rate_card)
    end
  end

  describe "validations" do
    describe "billing_scope validation" do
      subject(:plan_rate_card) { build(:plan_rate_card, billing_scope:) }

      let(:billing_scope) { "invalid" }

      it "rejects an unknown scope without raising on assignment" do
        expect(plan_rate_card).not_to be_valid
        expect(plan_rate_card.errors.of_kind?(:billing_scope, :inclusion)).to be(true)
      end

      context "when the scope is nil" do
        let(:billing_scope) { nil }

        it "requires a scope" do
          expect(plan_rate_card).not_to be_valid
          expect(plan_rate_card.errors.of_kind?(:billing_scope, :inclusion)).to be(true)
        end
      end
    end

    describe "uniqueness of (catalog_plan, rate_card)" do
      it "rejects a duplicate catalog_plan / rate_card pair" do
        existing = create(:plan_rate_card)
        duplicate = build(
          :plan_rate_card,
          organization: existing.organization,
          catalog_plan: existing.catalog_plan,
          rate_card: existing.rate_card
        )
        duplicate.valid?
        expect(duplicate.errors.where(:rate_card_id, :taken)).to be_present
      end

      it "allows a different rate_card on the same catalog_plan" do
        existing = create(:plan_rate_card)
        other_card = create(:rate_card, organization: existing.organization)
        sibling = build(
          :plan_rate_card,
          organization: existing.organization,
          catalog_plan: existing.catalog_plan,
          rate_card: other_card
        )
        expect(sibling).to be_valid
      end
    end

    describe "units" do
      it "rejects a negative value and accepts zero or nil" do
        entry = build(:plan_rate_card, units: -1)
        expect(entry).not_to be_valid
        expect(entry.errors.where(:units, :greater_than_or_equal_to)).to be_present

        expect(build(:plan_rate_card, units: 0)).to be_valid
        expect(build(:plan_rate_card, units: nil)).to be_valid
      end
    end
  end

  describe "Scopes" do
    describe ".priced" do
      let(:organization) { create(:organization) }

      it "takes the cards whose rate card has a rate" do
        priced = create(:plan_rate_card, organization:, rate_card: create(:rate_card_rate, organization:).rate_card)
        create(:plan_rate_card, organization:)

        expect(described_class.priced).to contain_exactly(priced)
      end
    end

    describe ".for_slice" do
      let(:organization) { create(:organization) }
      let(:product) { create(:product, organization:) }
      let(:product_filter) { create(:product_filter, organization:, product:) }
      let(:product_card) { create(:plan_rate_card, organization:, rate_card: create(:rate_card, organization:, product:)) }
      let(:filter_card) do
        create(:plan_rate_card, organization:, rate_card: create(:rate_card, organization:, product:, product_filter:))
      end

      before do
        product_card
        filter_card
        create(:plan_rate_card, organization:)
      end

      it "takes the cards whose rate card prices the product alone" do
        expect(described_class.for_slice(product.id, nil)).to eq([product_card])
      end

      it "takes the cards whose rate card prices the product filter" do
        expect(described_class.for_slice(product.id, product_filter.id)).to eq([filter_card])
      end
    end
  end

  describe "#edit_error_code" do
    it "is nil while the plan has no contracts" do
      expect(create(:plan_rate_card).edit_error_code).to be_nil
    end

    it "is plan_locked once the plan has contracts" do
      card = create(:plan_rate_card)
      create(:contract, organization: card.organization, catalog_plan: card.catalog_plan)

      expect(card.edit_error_code).to eq("plan_locked")
    end

    it "is nil when the plan's contracts don't follow it" do
      card = create(:plan_rate_card)
      create(:contract, organization: card.organization, catalog_plan: card.catalog_plan, sync_from_plan: false)

      expect(card.edit_error_code).to be_nil
    end
  end
end
