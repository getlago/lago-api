# frozen_string_literal: true

require "rails_helper"

RSpec.describe Coupons::CreateService do
  subject(:create_service) { described_class.new(create_args) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }
  let(:coupon_code) { "free-beer" }

  describe "create" do
    let(:expiration_at) { (Time.current + 3.days).end_of_day }
    let(:create_args) do
      {
        name: "Super Coupon",
        code: coupon_code,
        description: "This is a description",
        organization_id: organization.id,
        coupon_type: "fixed_amount",
        frequency: "once",
        amount_cents: 100,
        amount_currency: "EUR",
        expiration: "time_limit",
        reusable: false,
        expiration_at:
      }
    end

    it "creates a coupon" do
      expect { create_service.call }
        .to change(Coupon, :count).by(1)
    end

    it "produces an activity log" do
      coupon = described_class.call(create_args).coupon

      expect(Utils::ActivityLog).to have_produced("coupon.created").after_commit.with(coupon)
    end

    it "enqueues a coupon.created webhook" do
      result = create_service.call

      expect(SendWebhookJob).to have_been_enqueued.with("coupon.created", result.coupon)
    end

    context "with code already used by a deleted coupon" do
      it "creates an coupon with the same code" do
        create(:coupon, :deleted, organization:, code: coupon_code)

        expect { create_service.call }.to change(Coupon, :count).by(1)

        coupons = organization.coupons.with_discarded
        expect(coupons.count).to eq(2)
        expect(coupons.pluck(:code).uniq).to eq([coupon_code])
      end
    end

    context "when coupon type is percentage" do
      let(:create_args) do
        {
          name: "Super Coupon",
          code: "free-beer",
          organization_id: organization.id,
          coupon_type: "percentage",
          frequency: "once",
          percentage_rate: 20.00,
          expiration: "time_limit",
          expiration_at: (Time.current + 3.days).iso8601
        }
      end

      it "creates a coupon" do
        expect { create_service.call }
          .to change(Coupon, :count).by(1)
      end
    end

    context "with non-ISO8601 expiration_at" do
      let(:expiration_at) { "2064-12-13 12:00:00" }

      it "creates a coupon" do
        expect { create_service.call }
          .to change(Coupon, :count).by(1)
      end
    end

    context "with validation error" do
      before do
        create(:coupon, organization:, code: coupon_code)
      end

      it "returns an error" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:code]).to eq(["value_already_exist"])
      end
    end

    context "when a concurrent create took the code" do
      let(:constraint) { "index_coupons_on_organization_id_and_code" }
      let(:database_result) { instance_double(PG::Result, error_field: constraint) }
      let(:database_error) { PG::UniqueViolation.new("duplicate value") }
      let(:write_error) { ActiveRecord::RecordNotUnique.new("duplicate value") }

      before do
        allow(database_error).to receive(:result).and_return(database_result)
        allow(Coupon).to receive(:new).and_wrap_original do |original, **attributes|
          original.call(**attributes).tap { allow(it).to receive(:save!) { raise write_error, cause: database_error } }
        end
      end

      it "returns value_already_exist on code" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(code: ["value_already_exist"])
      end

      context "with another constraint" do
        let(:constraint) { "coupons_pkey" }

        it "raises the database error" do
          expect { create_service.call }.to raise_error(ActiveRecord::RecordNotUnique)
        end
      end
    end

    context "with expiration_at in the past" do
      let(:expiration_at) { (Time.current - 3.days).end_of_day }

      it "returns an error" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:expiration_at]).to eq(["invalid_date"])
      end
    end

    context "with invalid expiration_at" do
      let(:expiration_at) { "invalid-date" }

      it "returns an error" do
        result = create_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:expiration_at]).to eq(["invalid_date"])
      end
    end

    context "when frequency is recurring without frequency_duration" do
      let(:create_args) do
        {
          name: "Super Coupon",
          code: coupon_code,
          organization_id: organization.id,
          coupon_type: "fixed_amount",
          frequency: "recurring",
          amount_cents: 100,
          amount_currency: "EUR",
          expiration: "no_expiration",
          reusable: false
        }
      end

      it "fails with a validation error" do
        expect { create_service.call }.not_to change(Coupon, :count)

        result = create_service.call
        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:frequency_duration]).to eq(["value_is_mandatory", "is not a number"])
      end
    end

    context "with plan limitations in graphql context" do
      let_it_be(:plan) { create(:plan, organization:) }
      let(:create_args) do
        {
          name: "Super Coupon",
          code: "free-beer",
          organization_id: organization.id,
          coupon_type: "fixed_amount",
          frequency: "once",
          amount_cents: 100,
          amount_currency: "EUR",
          expiration: "time_limit",
          reusable: false,
          expiration_at:,
          applies_to: {
            plan_ids: [plan.id]
          }
        }
      end

      before { CurrentContext.source = "graphql" }

      it "creates a coupon" do
        expect { create_service.call }
          .to change(Coupon, :count).by(1)
      end

      it "creates a coupon target" do
        expect { create_service.call }
          .to change(CouponTarget, :count).by(1)
      end
    end

    context "with plan limitations in api context" do
      let_it_be(:plan) { create(:plan, organization:) }
      let(:create_args) do
        {
          name: "Super Coupon",
          code: "free-beer",
          organization_id: organization.id,
          coupon_type: "fixed_amount",
          frequency: "once",
          amount_cents: 100,
          amount_currency: "EUR",
          expiration: "time_limit",
          reusable: false,
          expiration_at:,
          applies_to: {
            plan_codes: [plan.code]
          }
        }
      end

      before { CurrentContext.source = "api" }

      it "creates a coupon" do
        expect { create_service.call }
          .to change(Coupon, :count).by(1)
      end

      it "creates a coupon target" do
        expect { create_service.call }
          .to change(CouponTarget, :count).by(1)
      end

      context "when a parent plan has childs" do
        let_it_be(:child_plan) { create(:plan, organization:, parent: plan, code: plan.code) }

        before { child_plan }

        it "creates a coupon" do
          expect { create_service.call }
            .to change(Coupon, :count).by(1)
        end

        it "creates a coupon target" do
          expect { create_service.call }
            .to change(CouponTarget, :count).by(2)
        end
      end
    end

    context "with billable metric limitations in graphql context" do
      let_it_be(:billable_metric) { create(:billable_metric, organization:) }
      let(:create_args) do
        {
          name: "Super Coupon",
          code: "free-beer",
          organization_id: organization.id,
          coupon_type: "fixed_amount",
          frequency: "once",
          amount_cents: 100,
          amount_currency: "EUR",
          expiration: "time_limit",
          reusable: false,
          expiration_at:,
          applies_to: {
            billable_metric_ids: [billable_metric.id]
          }
        }
      end

      before { CurrentContext.source = "graphql" }

      it "creates a coupon" do
        expect { create_service.call }
          .to change(Coupon, :count).by(1)
      end

      it "creates a coupon target" do
        expect { create_service.call }
          .to change(CouponTarget, :count).by(1)
      end

      context "with multiple limitation types" do
        let(:plan) { create(:plan, organization:) }
        let(:create_args) do
          {
            name: "Super Coupon",
            code: "free-beer",
            organization_id: organization.id,
            coupon_type: "fixed_amount",
            frequency: "once",
            amount_cents: 100,
            amount_currency: "EUR",
            expiration: "time_limit",
            reusable: false,
            expiration_at:,
            applies_to: {
              billable_metric_ids: [billable_metric.id],
              plan_ids: [plan.id]
            }
          }
        end

        it "returns an error" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("only_one_limitation_type_per_coupon_allowed")
        end
      end

      context "with invalid billable metric" do
        let(:create_args) do
          {
            name: "Super Coupon",
            code: "free-beer",
            organization_id: organization.id,
            coupon_type: "fixed_amount",
            frequency: "once",
            amount_cents: 100,
            amount_currency: "EUR",
            expiration: "time_limit",
            reusable: false,
            expiration_at:,
            applies_to: {
              billable_metric_ids: [billable_metric.id, "invalid"]
            }
          }
        end

        it "returns an error" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.message).to eq("billable_metrics_not_found")
        end
      end
    end

    context "with billable metric limitations in api context" do
      let_it_be(:billable_metric) { create(:billable_metric, organization:) }
      let(:create_args) do
        {
          name: "Super Coupon",
          code: "free-beer",
          organization_id: organization.id,
          coupon_type: "fixed_amount",
          frequency: "once",
          amount_cents: 100,
          amount_currency: "EUR",
          expiration: "time_limit",
          reusable: false,
          expiration_at:,
          applies_to: {
            billable_metric_codes: [billable_metric.code]
          }
        }
      end

      before { CurrentContext.source = "api" }

      it "creates a coupon" do
        expect { create_service.call }
          .to change(Coupon, :count).by(1)
      end

      it "creates a coupon target" do
        expect { create_service.call }
          .to change(CouponTarget, :count).by(1)
      end
    end

    context "with fee type limitations" do
      let(:applies_to) { {fee_types: ["subscription"]} }
      let(:create_args) do
        {
          name: "Super Coupon",
          code: "free-beer",
          organization_id: organization.id,
          coupon_type: "fixed_amount",
          frequency: "once",
          amount_cents: 100,
          amount_currency: "EUR",
          expiration: "time_limit",
          reusable: false,
          expiration_at:,
          applies_to:
        }
      end

      it "creates a coupon with the allowed fee types" do
        result = create_service.call

        expect(result).to be_success
        expect(result.coupon.allowed_fee_types).to eq(["subscription"])
        expect(result.coupon.limited_fee_types?).to eq(true)
      end

      context "when combined with plan limitations in api context" do
        let_it_be(:plan) { create(:plan, organization:) }
        let(:applies_to) { {plan_codes: [plan.code], fee_types: ["subscription"]} }

        before { CurrentContext.source = "api" }

        it "returns an error and creates nothing" do
          result = nil

          expect { result = create_service.call }
            .to not_change(Coupon, :count)
            .and not_change(CouponTarget, :count)

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("only_one_limitation_type_per_coupon_allowed")
        end
      end

      context "with an invalid fee type" do
        let(:applies_to) { {fee_types: ["add_on"]} }

        it "returns a validation error" do
          result = create_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:allowed_fee_types]).to eq(["invalid_fee_types"])
        end
      end

      context "when combined with billable metric limitations in graphql context" do
        let_it_be(:billable_metric) { create(:billable_metric, organization:) }
        let(:applies_to) { {billable_metric_ids: [billable_metric.id], fee_types: ["charge", "subscription"]} }

        before { CurrentContext.source = "graphql" }

        it "returns an error and creates nothing" do
          result = nil

          expect { result = create_service.call }
            .to not_change(Coupon, :count)
            .and not_change(CouponTarget, :count)

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("only_one_limitation_type_per_coupon_allowed")
        end
      end

      context "when combined with an empty plan list in api context" do
        let(:applies_to) { {plan_codes: [], fee_types: ["subscription"]} }

        before { CurrentContext.source = "api" }

        it "creates a coupon limited to the fee types only" do
          result = create_service.call

          expect(result).to be_success
          expect(result.coupon.limited_plans).to eq(false)
          expect(result.coupon.allowed_fee_types).to eq(["subscription"])
        end
      end
    end
  end
end
