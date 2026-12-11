# frozen_string_literal: true

require "rails_helper"

RSpec.describe Coupon do
  subject(:coupon) { build(:coupon) }

  it_behaves_like "paper_trail traceable"

  describe "associations" do
    it do
      expect(coupon).to belong_to(:organization)
      expect(coupon).to have_many(:applied_coupons)
      expect(coupon).to have_many(:customers).through(:applied_coupons)
      expect(coupon).to have_many(:coupon_targets)
      expect(coupon).to have_many(:plans).through(:coupon_targets)
      expect(coupon).to have_many(:catalog_plans).through(:coupon_targets)
      expect(coupon).to have_many(:billable_metrics).through(:coupon_targets)
    end
  end

  describe "#customers" do
    subject(:coupon) { create(:coupon) }

    let(:kept_customer) { create(:customer) }
    let(:deleted_customer) { create(:customer, :deleted) }

    before do
      create(:applied_coupon, coupon:, customer: kept_customer)
      create(:applied_coupon, coupon:, customer: deleted_customer)
    end

    it "does not return deleted customers" do
      expect(coupon.customers).to eq([kept_customer])
    end
  end

  describe "Clickhouse associations", clickhouse: true do
    it { is_expected.to have_many(:activity_logs).class_name("Clickhouse::ActivityLog").order(logged_at: :desc) }

    describe "#activity_logs" do
      subject(:coupon) { create(:coupon) }

      let(:membership) { create(:membership, organization: coupon.organization) }
      let(:older_log) { create(:clickhouse_activity_log, membership:, resource: coupon, logged_at: 2.days.ago) }
      let(:newer_log) { create(:clickhouse_activity_log, membership:, resource: coupon, logged_at: 1.day.ago) }

      before do
        older_log
        newer_log
        other_coupon = create(:coupon)
        create(:clickhouse_activity_log, membership: create(:membership, organization: other_coupon.organization), resource: other_coupon)
      end

      it "lists the logs of the coupon, newest first" do
        expect(coupon.activity_logs.map(&:activity_id)).to eq([newer_log.activity_id, older_log.activity_id])
      end
    end
  end

  it { is_expected.to validate_numericality_of(:amount_cents).is_greater_than(0).allow_nil }

  specify do
    expect(subject)
      .to validate_inclusion_of(:amount_currency)
      .in_array(described_class.currency_list)
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:name) }
    it { is_expected.to validate_presence_of(:code) }
    it { is_expected.to validate_exclusion_of(:reusable).in_array([nil]) }

    describe "of code uniqueness" do
      subject(:coupon) { build(:coupon, organization:, code: "promo") }

      let(:organization) { create(:organization) }

      context "when a kept coupon of the organization has the code" do
        before { create(:coupon, organization:, code: "promo") }

        it "adds an error" do
          expect(coupon).not_to be_valid
          expect(coupon.errors.where(:code, :taken)).to be_present
        end
      end

      context "when only a deleted coupon of the organization has the code" do
        before { create(:coupon, :deleted, organization:, code: "promo") }

        it { is_expected.to be_valid }
      end

      context "when a coupon of another organization has the code" do
        before { create(:coupon, code: "promo") }

        it { is_expected.to be_valid }
      end
    end

    describe "of amount cents" do
      subject { coupon }

      let(:coupon) { build_stubbed(:coupon, coupon_type:) }

      context "when coupon type is fixed amount" do
        let(:coupon_type) { :fixed_amount }

        it { is_expected.to validate_presence_of(:amount_cents) }
      end

      context "when coupon type is percentage" do
        let(:coupon_type) { :percentage }

        it { is_expected.not_to validate_presence_of(:amount_cents) }
      end
    end

    describe "of amount currency" do
      subject { coupon }

      let(:coupon) { build_stubbed(:coupon, coupon_type:) }

      context "when coupon type is fixed amount" do
        let(:coupon_type) { :fixed_amount }

        it { is_expected.to validate_presence_of(:amount_currency) }
      end

      context "when coupon type is percentage" do
        let(:coupon_type) { :percentage }

        it { is_expected.not_to validate_presence_of(:amount_currency) }
      end
    end

    describe "of percentage rate" do
      subject { coupon }

      let(:coupon) { build_stubbed(:coupon, coupon_type:) }

      context "when coupon type is fixed amount" do
        let(:coupon_type) { :fixed_amount }

        it { is_expected.not_to validate_presence_of(:percentage_rate) }
      end

      context "when coupon type is percentage" do
        let(:coupon_type) { :percentage }

        it { is_expected.to validate_presence_of(:percentage_rate) }
      end
    end

    describe "of frequency_duration" do
      subject(:coupon) { build(:coupon, frequency:) }

      context "when recurring" do
        let(:frequency) { "recurring" }

        it { is_expected.to validate_presence_of(:frequency_duration).with_message("value_is_mandatory") }
        it { is_expected.to validate_numericality_of(:frequency_duration).is_greater_than(0) }
      end

      context "when once" do
        let(:frequency) { "once" }

        it { is_expected.not_to validate_presence_of(:frequency_duration) }
      end

      context "when forever" do
        let(:frequency) { "forever" }

        it { is_expected.not_to validate_presence_of(:frequency_duration) }
      end
    end
  end

  describe "soft deletion" do
    let(:discarded_coupon) { create(:coupon) }

    before { discarded_coupon.discard! }

    it "hides discarded coupons behind the default scope" do
      expect(discarded_coupon.deleted_at).to be_present
      expect(described_class.all).not_to include(discarded_coupon)
      expect(described_class.with_discarded).to include(discarded_coupon)
    end
  end

  describe ".mark_as_terminated" do
    it "terminates the coupon" do
      coupon.mark_as_terminated!

      expect(coupon).to be_terminated
      expect(coupon.terminated_at).to be_present
    end
  end

  describe "LIMITATION_FEE_TYPES" do
    it "lists the fee types a subscription invoice can carry" do
      expect(described_class::LIMITATION_FEE_TYPES).to eq(%w[subscription charge fixed_charge commitment])
    end
  end

  describe "#limited_fee_types?" do
    it "returns whether allowed fee types are set" do
      expect(build(:coupon).limited_fee_types?).to eq(false)
      expect(build(:coupon, allowed_fee_types: ["subscription"]).limited_fee_types?).to eq(true)
    end
  end
end
