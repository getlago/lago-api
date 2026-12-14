# frozen_string_literal: true

RSpec.describe CouponTarget do
  subject(:coupon_target) { build(:coupon_plan) }

  describe "associations" do
    it do
      expect(coupon_target).to belong_to(:coupon)
      expect(coupon_target).to belong_to(:organization)
      expect(coupon_target).to belong_to(:plan).optional
      expect(coupon_target).to belong_to(:catalog_plan).optional
      expect(coupon_target).to belong_to(:billable_metric).optional
    end
  end

  describe "soft deletion" do
    let(:discarded_target) { create(:coupon_plan) }

    before { discarded_target.discard! }

    it "hides discarded targets behind the default scope" do
      expect(described_class.all).not_to include(discarded_target)
      expect(described_class.with_discarded).to include(discarded_target)
    end
  end

  describe "validations" do
    describe "single_plan_target" do
      it "allows targeting only a catalog plan" do
        expect(build(:coupon_catalog_plan)).to be_valid
      end

      it "rejects targeting a legacy and a catalog plan at once" do
        target = build(:coupon_plan, catalog_plan: build(:catalog_plan))

        expect(target).not_to be_valid
        expect(target.errors.where(:base, :single_plan_target)).to be_present
        expect(target.errors.messages[:base]).to eq(["single_plan_target"])
      end
    end

    describe "database parent guard" do
      it "rejects a target with both plans even past model validation" do
        target = create(:coupon_plan)
        target.catalog_plan = create(:catalog_plan, organization: target.organization)

        expect { target.save(validate: false) }.to raise_error(ActiveRecord::StatementInvalid)
      end
    end
  end
end
