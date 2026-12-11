# frozen_string_literal: true

require "rails_helper"

RSpec.describe AppliedCoupon do
  subject(:applied_coupon) { create(:applied_coupon) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:customer) { create_default(:customer) }

  it_behaves_like "paper_trail traceable"

  describe "associations" do
    subject(:applied_coupon) { create(:applied_coupon, coupon: create(:coupon, :deleted)) }

    it { is_expected.to belong_to(:coupon) }
    it { expect(subject.coupon).not_to be_nil }

    it { is_expected.to belong_to(:customer) }
    it { is_expected.to belong_to(:organization) }
    it { is_expected.to have_many(:credits) }

    context "when the customer is deleted" do
      subject(:applied_coupon) do
        create(:applied_coupon, customer: create(:customer, :deleted)).reload
      end

      it { expect(subject.customer).not_to be_nil }
    end
  end

  describe "enums" do
    it { is_expected.to define_enum_for(:status).with_values(%i[active terminated]) }
    it { is_expected.to define_enum_for(:frequency).with_values(%i[once recurring forever]) }
  end

  describe "Scopes" do
    describe ".in_application_order" do
      let(:unlimited) { create(:applied_coupon, customer:, created_at: 4.days.ago) }
      let(:fee_type_limited) do
        create(:applied_coupon, customer:, created_at: 3.days.ago, coupon: create(:coupon, allowed_fee_types: ["subscription"]))
      end
      let(:plan_limited) do
        create(:applied_coupon, customer:, created_at: 2.days.ago, coupon: create(:coupon, limited_plans: true))
      end
      let(:billable_metric_limited) do
        create(:applied_coupon, customer:, created_at: 1.day.ago, coupon: create(:coupon, limited_billable_metrics: true))
      end
      let(:plan_and_fee_type_limited) do
        create(:applied_coupon, customer:, created_at: 1.hour.ago, coupon: create(:coupon, limited_plans: true, allowed_fee_types: ["subscription"]))
      end

      before do
        unlimited
        fee_type_limited
        plan_limited
        billable_metric_limited
        plan_and_fee_type_limited
      end

      it "orders from the most specific to the least specific limitation" do
        expect(customer.applied_coupons.in_application_order).to eq(
          [billable_metric_limited, plan_and_fee_type_limited, fee_type_limited, plan_limited, unlimited]
        )
      end
    end
  end

  describe "validations" do
    it { is_expected.to validate_numericality_of(:amount_cents).is_greater_than_or_equal_to(0) }
    it { is_expected.to validate_inclusion_of(:amount_currency).in_array(described_class.currency_list) }

    describe "of frequency_duration" do
      subject(:applied_coupon) { build(:applied_coupon, frequency:) }

      context "when recurring" do
        let(:frequency) { "recurring" }

        it { is_expected.to validate_presence_of(:frequency_duration).with_message("value_is_mandatory") }
        it { is_expected.to validate_numericality_of(:frequency_duration).is_greater_than(0) }
        it { is_expected.to validate_presence_of(:frequency_duration_remaining).with_message("value_is_mandatory") }
        it { is_expected.to validate_numericality_of(:frequency_duration_remaining).is_greater_than_or_equal_to(0) }
      end

      context "when once" do
        let(:frequency) { "once" }

        it { is_expected.not_to validate_presence_of(:frequency_duration) }
        it { is_expected.not_to validate_presence_of(:frequency_duration_remaining) }
      end

      context "when forever" do
        let(:frequency) { "forever" }

        it { is_expected.not_to validate_presence_of(:frequency_duration) }
        it { is_expected.not_to validate_presence_of(:frequency_duration_remaining) }
      end
    end
  end

  describe "#remaining_amount" do
    let(:applied_coupon) { create(:applied_coupon, amount_cents: 50) }
    let(:invoice) { create(:invoice) }

    before do
      create(:credit, applied_coupon: applied_coupon, amount_cents: 10, invoice: invoice)
    end

    context "when invoice is not voided" do
      it "returns the amount minus credit" do
        expect(applied_coupon.remaining_amount).to eq(40)
      end
    end

    context "when invoice is voided" do
      let(:invoice) { create(:invoice, status: :voided) }

      it "ignores the credit amount" do
        expect(applied_coupon.remaining_amount).to eq(50)
      end
    end

    context "when invoice is closed" do
      let(:invoice) { create(:invoice, status: :closed) }

      it "ignores the credit amount" do
        expect(applied_coupon.remaining_amount).to eq(50)
      end
    end
  end

  describe "#mark_as_terminated!" do
    it "marks the applied coupon as terminated" do
      expect { applied_coupon.mark_as_terminated! }.to change(applied_coupon, :status).to("terminated").and \
        change(applied_coupon, :terminated_at).to be_present
    end
  end
end
