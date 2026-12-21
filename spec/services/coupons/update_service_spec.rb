# frozen_string_literal: true

require "rails_helper"

RSpec.describe Coupons::UpdateService do
  subject(:update_service) { described_class.new(coupon:, params:) }

  let_it_be(:organization) { create_default(:organization) }
  let_it_be(:membership) { create(:membership) }

  let(:coupon) { create(:coupon, organization:) }

  let(:params) do
    {
      name:,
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

  let(:name) { "new name" }
  let(:expiration_at) { Time.current + 30.days }
  let(:applies_to) { nil }

  describe "#call" do
    it "updates the coupon" do
      result = update_service.call

      expect(result).to be_success

      expect(result.coupon.name).to eq("new name")
      expect(result.coupon.amount_cents).to eq(100)
      expect(result.coupon.amount_currency).to eq("EUR")
      expect(result.coupon.expiration).to eq("time_limit")
      expect(result.coupon.reusable).to eq(false)
      expect(result.coupon.expiration_at.to_s).to eq(expiration_at.to_s)
    end

    it "produces an activity log" do
      described_class.call(coupon:, params:)

      expect(Utils::ActivityLog).to have_produced("coupon.updated").after_commit.with(coupon)
    end

    it "enqueues a coupon.updated webhook" do
      result = update_service.call

      expect(SendWebhookJob).to have_been_enqueued.with("coupon.updated", result.coupon)
    end

    context "when a concurrent update took the code" do
      let(:constraint) { "index_coupons_on_organization_id_and_code" }
      let(:database_result) { instance_double(PG::Result, error_field: constraint) }
      let(:database_error) { PG::UniqueViolation.new("duplicate value") }
      let(:write_error) { ActiveRecord::RecordNotUnique.new("duplicate value") }

      before do
        allow(database_error).to receive(:result).and_return(database_result)
        allow(coupon).to receive(:save!) { raise write_error, cause: database_error }
      end

      it "returns value_already_exist on code" do
        result = update_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages).to eq(code: ["value_already_exist"])
      end

      context "with another constraint" do
        let(:constraint) { "coupons_pkey" }

        it "raises the database error" do
          expect { update_service.call }.to raise_error(ActiveRecord::RecordNotUnique)
        end
      end
    end

    context "with validation error" do
      let(:name) { nil }

      it "returns an error" do
        result = update_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:name]).to eq(["value_is_mandatory"])
      end
    end

    context "when frequency is recurring without frequency_duration" do
      let(:params) do
        {
          name:,
          coupon_type: "fixed_amount",
          frequency: "recurring",
          amount_cents: 100,
          amount_currency: "EUR",
          expiration: "no_expiration",
          reusable: false
        }
      end

      it "fails with a validation error" do
        result = update_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::ValidationFailure)
        expect(result.error.messages[:frequency_duration]).to eq(["value_is_mandatory", "is not a number"])
      end
    end

    context "with new plan limitations" do
      let_it_be(:plan) { create(:plan, organization:) }
      let_it_be(:plan_second) { create(:plan, organization:) }
      let(:coupon_plan) { create(:coupon_plan, coupon:, plan:) }
      let(:applies_to) { {plan_ids: [plan.id, plan_second.id]} }

      before do
        CurrentContext.source = "graphql"

        plan_second
        coupon_plan
      end

      it "creates new coupon target" do
        expect { update_service.call }.to change(CouponTarget, :count).by(1)
      end

      context "with API context" do
        before { CurrentContext.source = "api" }

        let(:applies_to) { {plan_codes: [plan.code, plan_second.code]} }

        it "creates new coupon target using plan code" do
          expect { update_service.call }.to change(CouponTarget, :count).by(1)
        end
      end
    end

    context "with coupon plans to delete" do
      let(:plan) { create(:plan, organization:) }
      let(:coupon_plan) { create(:coupon_plan, coupon:, plan:) }
      let(:applies_to) { {plan_ids: []} }

      before do
        CurrentContext.source = "graphql"

        coupon_plan
      end

      it "deletes a coupon plan" do
        expect { update_service.call }.to change(CouponTarget, :count).by(-1)
      end
    end

    context "with new billable metric limitations" do
      let_it_be(:billable_metric) { create(:billable_metric, organization:) }
      let_it_be(:billable_metric_second) { create(:billable_metric, organization:) }
      let(:coupon_billable_metric) { create(:coupon_billable_metric, coupon:, billable_metric:) }
      let(:applies_to) { {billable_metric_ids: [billable_metric.id, billable_metric_second.id]} }

      before do
        CurrentContext.source = "graphql"

        billable_metric_second
        coupon_billable_metric
      end

      it "creates new coupon target" do
        expect { update_service.call }.to change(CouponTarget, :count).by(1)
      end

      context "with API context" do
        before { CurrentContext.source = "api" }

        let(:applies_to) { {billable_metric_codes: [billable_metric.code, billable_metric_second.code]} }

        it "creates new coupon target using billable metric code" do
          expect { update_service.call }.to change(CouponTarget, :count).by(1)
        end
      end

      context "with multiple limitation types" do
        let(:plan) { create(:plan, organization:) }
        let(:applies_to) do
          {
            billable_metric_ids: [billable_metric.id, billable_metric_second.id],
            plan_ids: [plan.id]
          }
        end

        it "returns an error" do
          result = update_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
          expect(result.error.code).to eq("only_one_limitation_type_per_coupon_allowed")
        end
      end

      context "with invalid billable metric" do
        let(:applies_to) do
          {
            billable_metric_ids: [billable_metric.id, billable_metric_second.id, "invalid"]
          }
        end

        it "returns an error" do
          result = update_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::NotFoundFailure)
          expect(result.error.message).to eq("billable_metrics_not_found")
        end
      end
    end

    context "with coupon billable metrics to delete" do
      let(:billable_metric) { create(:billable_metric, organization:) }
      let(:coupon_billable_metric) { create(:coupon_billable_metric, coupon:, billable_metric:) }
      let(:applies_to) { {plan_ids: []} }

      before do
        CurrentContext.source = "graphql"

        coupon_billable_metric
      end

      it "deletes a coupon billable metric" do
        expect { update_service.call }.to change(CouponTarget, :count).by(-1)
      end
    end

    context "with fee type limitations" do
      let(:applies_to) { {fee_types: ["subscription", "charge"]} }

      it "updates the allowed fee types" do
        result = update_service.call

        expect(result).to be_success
        expect(result.coupon.allowed_fee_types).to eq(%w[subscription charge])
      end

      context "when the key is omitted" do
        let(:coupon) { create(:coupon, organization:, allowed_fee_types: ["subscription"]) }
        let(:applies_to) { nil }

        it "keeps the stored fee types" do
          result = update_service.call

          expect(result).to be_success
          expect(result.coupon.allowed_fee_types).to eq(["subscription"])
        end
      end

      context "when the list is empty" do
        let(:coupon) { create(:coupon, organization:, allowed_fee_types: ["subscription"]) }
        let(:applies_to) { {fee_types: []} }

        it "clears the fee types" do
          result = update_service.call

          expect(result).to be_success
          expect(result.coupon.allowed_fee_types).to eq([])
        end
      end

      context "with an invalid fee type" do
        let(:applies_to) { {fee_types: ["credit_purchase"]} }

        it "returns a validation error" do
          result = update_service.call

          expect(result).not_to be_success
          expect(result.error).to be_a(BaseService::ValidationFailure)
          expect(result.error.messages[:allowed_fee_types]).to eq(["invalid_fee_types"])
        end
      end

      context "when the coupon is limited to billable metrics" do
        let_it_be(:billable_metric) { create(:billable_metric, organization:) }
        let(:coupon) { create(:coupon, organization:, limited_billable_metrics: true) }
        let(:applies_to) { {fee_types: ["subscription"]} }

        before do
          CurrentContext.source = "graphql"
          create(:coupon_billable_metric, coupon:, billable_metric:)
        end

        it "replaces the billable metric limitation with the fee types" do
          result = update_service.call

          expect(result).to be_success
          expect(result.coupon.allowed_fee_types).to eq(["subscription"])
          expect(result.coupon.limited_billable_metrics).to eq(false)
          expect(result.coupon.billable_metrics).to eq([])
        end

        context "when billable metrics are sent with the fee types" do
          let(:applies_to) { {billable_metric_ids: [billable_metric.id], fee_types: ["subscription"]} }

          it "returns an error and keeps the coupon unchanged" do
            result = update_service.call

            expect(result).not_to be_success
            expect(result.error).to be_a(BaseService::MethodNotAllowedFailure)
            expect(result.error.code).to eq("only_one_limitation_type_per_coupon_allowed")
            expect(coupon.reload).to have_attributes(limited_billable_metrics: true, allowed_fee_types: [])
            expect(coupon.name).not_to eq("new name")
            expect(coupon.billable_metrics).to eq([billable_metric])
          end
        end
      end

      context "when the coupon is limited to plans" do
        let_it_be(:plan) { create(:plan, organization:) }
        let(:coupon) { create(:coupon, organization:, limited_plans: true) }
        let(:applies_to) { {fee_types: ["charge"]} }

        before do
          CurrentContext.source = "api"
          create(:coupon_plan, coupon:, plan:)
        end

        it "replaces the plan limitation with the fee types" do
          result = update_service.call

          expect(result).to be_success
          expect(result.coupon.allowed_fee_types).to eq(["charge"])
          expect(result.coupon.limited_plans).to eq(false)
          expect(result.coupon.plans).to eq([])
        end
      end

      context "when billable metrics are added to a coupon limited to fee types" do
        let_it_be(:billable_metric) { create(:billable_metric, organization:) }
        let(:coupon) { create(:coupon, organization:, allowed_fee_types: ["subscription"]) }
        let(:applies_to) { {billable_metric_ids: [billable_metric.id]} }

        before { CurrentContext.source = "graphql" }

        it "replaces the fee types with the billable metric limitation" do
          result = update_service.call

          expect(result).to be_success
          expect(result.coupon.billable_metrics).to eq([billable_metric])
          expect(result.coupon.limited_billable_metrics).to eq(true)
          expect(result.coupon.allowed_fee_types).to eq([])
        end
      end

      context "when the coupon was already applied" do
        let(:coupon) { create(:coupon, organization:, allowed_fee_types: ["subscription"]) }

        before { create(:applied_coupon, coupon:) }

        it "does not change the fee types" do
          result = update_service.call

          expect(result).to be_success
          expect(result.coupon.allowed_fee_types).to eq(["subscription"])
        end
      end
    end

    context "when coupon is not found" do
      let(:coupon) { nil }

      it "returns an error" do
        result = update_service.call

        expect(result).not_to be_success
        expect(result.error).to be_a(BaseService::NotFoundFailure)
        expect(result.error.error_code).to eq("coupon_not_found")
      end
    end
  end
end
