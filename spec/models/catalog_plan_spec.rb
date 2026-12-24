# frozen_string_literal: true

require "rails_helper"

RSpec.describe CatalogPlan do
  subject(:catalog_plan) { build(:catalog_plan) }

  it_behaves_like "paper_trail traceable"

  it_behaves_like "a catalog code", :catalog_plan

  describe "associations" do
    it do
      expect(catalog_plan).to belong_to(:organization)
      expect(catalog_plan).to have_many(:applied_rate_cards).class_name("PlanRateCard")
      expect(catalog_plan).to have_many(:wallets).class_name("PlanWallet")
      expect(catalog_plan).to have_many(:contracts)
      expect(catalog_plan).to have_many(:coupon_targets)
      expect(catalog_plan).to have_many(:coupons).through(:coupon_targets)
      expect(catalog_plan).to have_many(:applied_taxes).class_name("Plan::AppliedTax").dependent(:destroy)
      expect(catalog_plan).to have_many(:taxes).through(:applied_taxes)
      expect(catalog_plan).to have_many(:entitlements).class_name("Entitlement::Entitlement").dependent(:destroy)
      expect(catalog_plan).to have_many(:entitlement_values).through(:entitlements).source(:values)
      expect(catalog_plan).to have_one(:metadata).class_name("Metadata::ItemMetadata").dependent(:destroy)
    end
  end

  describe "validations" do
    it do
      expect(catalog_plan).to validate_presence_of(:name)
      expect(catalog_plan).to validate_presence_of(:code)
      expect(catalog_plan).to validate_presence_of(:currency)
      expect(build(:catalog_plan, currency: "EUR")).to be_valid
      expect(build(:catalog_plan, currency: "INVALID")).not_to be_valid
    end

    describe "code uniqueness" do
      let(:organization) { create(:organization) }

      it "rejects a duplicate code within the organization" do
        create(:catalog_plan, organization:, code: "dup")
        duplicate = build(:catalog_plan, organization:, code: "dup")

        expect(duplicate).not_to be_valid
        expect(duplicate.errors.where(:code, :taken)).to be_present
      end

      it "allows the same code in another organization" do
        create(:catalog_plan, organization:, code: "shared")

        expect(build(:catalog_plan, organization: create(:organization), code: "shared")).to be_valid
      end

      it "frees the code once the holder is discarded" do
        create(:catalog_plan, organization:, code: "dup").discard!

        expect(build(:catalog_plan, organization:, code: "dup")).to be_valid
      end
    end
  end

  describe "#attached_to_contracts?" do
    it "is true once a contract references the catalog plan" do
      catalog_plan = create(:catalog_plan)
      expect(catalog_plan.attached_to_contracts?).to be(false)

      create(:contract, organization: catalog_plan.organization, catalog_plan:)
      expect(catalog_plan.attached_to_contracts?).to be(true)
    end

    context "with a single contract" do
      let(:plan) { create(:catalog_plan) }
      let(:status) { :canceled }

      before do
        customer = create(:customer, organization: plan.organization)
        create(:contract, status, organization: plan.organization, customer:, catalog_plan: plan)
      end

      it "ignores a canceled contract, which never took effect" do
        expect(plan.attached_to_contracts?).to be(false)
      end

      %i[draft pending terminated].each do |contract_status|
        context "when it is #{contract_status}" do
          let(:status) { contract_status }

          it "counts it" do
            expect(plan.attached_to_contracts?).to be(true)
          end
        end
      end
    end
  end

  describe "#synced_to_contracts?" do
    let(:plan) { create(:catalog_plan) }
    let(:customer) { create(:customer, organization: plan.organization) }

    it "is false without a contract" do
      expect(plan.synced_to_contracts?).to be(false)
    end

    it "is false with a contract that doesn't follow the plan, which only counts as attached" do
      create(:contract, organization: plan.organization, customer:, catalog_plan: plan, sync_from_plan: false)

      expect(plan.synced_to_contracts?).to be(false)
      expect(plan.attached_to_contracts?).to be(true)
    end

    it "is false with a canceled contract" do
      create(:contract, :canceled, organization: plan.organization, customer:, catalog_plan: plan)

      expect(plan.synced_to_contracts?).to be(false)
    end

    [true, nil].each do |sync_from_plan|
      it "is true with a contract storing #{sync_from_plan.inspect}" do
        create(:contract, organization: plan.organization, customer:, catalog_plan: plan, sync_from_plan:)

        expect(plan.synced_to_contracts?).to be(true)
      end
    end
  end

  describe "soft deletion" do
    it "hides discarded records behind the default scope" do
      catalog_plan.save!
      catalog_plan.discard!

      expect(described_class.all).not_to include(catalog_plan)
      expect(described_class.with_discarded).to include(catalog_plan)
    end

    it "enforces code uniqueness among kept rows at the database level" do
      organization = create(:organization)
      create(:catalog_plan, organization:, code: "dup")
      duplicate = build(:catalog_plan, organization:, code: "dup")

      expect { duplicate.save(validate: false) }.to raise_error(ActiveRecord::RecordNotUnique)
    end
  end
end
